#!/usr/bin/env bash
# vps-starter-kit installer.
#
#   curl -fsSL https://raw.githubusercontent.com/<owner>/vps-starter-kit/main/install.sh | sudo bash
#   curl -fsSL .../install.sh | sudo bash -s -- --domain example.com --email you@example.com --yes ...
#
# Safer: download it, read it (less install.sh), then run it. See README.
#
# The whole script is wrapped in main() and only runs on the LAST line, so a
# download that is cut off half-way does nothing.

# shellcheck disable=SC1091
if [ -z "${BASH_VERSION:-}" ]; then
  echo "install.sh must be run with bash:  curl -fsSL <url> | sudo bash" >&2
  exit 1
fi
set -euo pipefail

# Release process: replace OWNER and set VSK_REF_DEFAULT to the release tag (e.g. v1.0.0).
VSK_REPO_URL_DEFAULT="https://github.com/OWNER/vps-starter-kit.git"
VSK_REF_DEFAULT="main"

# ---- output helpers --------------------------------------------------------------
if [ -t 2 ]; then C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else C_RED=''; C_GRN=''; C_YEL=''; C_BLD=''; C_OFF=''; fi
log()  { printf '%s[+]%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }
say()  { printf '%s\n' "$*" >&2; }

usage() {
  cat >&2 <<'USAGE'
Usage: install.sh [options]        (each option also has a VSK_* environment variable)

  --user NAME                 admin user to create               VSK_USER            (default: admin)
  --domain DOMAIN             main domain, e.g. example.com      VSK_DOMAIN          (required)
  --email ADDRESS             Let's Encrypt email (public mode)  VSK_EMAIL
  --logs-subdomain LABEL      logs host label or full hostname   VSK_LOGS_SUBDOMAIN   (default: logs -> logs.<domain>)
  --timezone TZ               IANA time zone                     VSK_TIMEZONE        (default: UTC)
  --swap SIZE                 2G, 512M, or 0 for none            VSK_SWAP            (default: 2G)
  --ssh-key FILE|KEY          public key for the admin user      VSK_SSH_KEY         (needed if root has no key)
  --dozzle-password-file F    file with the Dozzle password      VSK_DOZZLE_PASSWORD_FILE
  --mode public|tunnel|local  how the server is reached          VSK_MODE            (default: public)
  --tunnel-token-file F       Cloudflare tunnel token (tunnel)   VSK_TUNNEL_TOKEN_FILE
  --no-apps                   do not start the example app       VSK_NO_APPS=1
  --dry-run                   show the plan, change nothing      VSK_DRY_RUN=1
  --yes                       no questions; missing values fail  VSK_YES=1
  -h, --help

Environment only: VSK_SSH_PORT (22), VSK_REPO_URL, VSK_REF, VSK_INSTALL_DIR (/opt/vps-starter-kit),
                  VSK_DOZZLE_USER (admin), VSK_SKIP_IP_CHECK=1
USAGE
}

# ---- validators ------------------------------------------------------------------
is_ipv4()    { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_host()    { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] && [[ $1 != *..* ]]; }
is_user()    { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && [ "$1" != root ]; }
is_tz()      { [[ $1 =~ ^[A-Za-z0-9_+/-]+$ ]] && [[ $1 != *..* ]]; }
is_swap()    { [[ $1 =~ ^(0|[1-9][0-9]*[MG])$ ]]; }
is_email()   { [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; }
is_mode()    { case $1 in public|tunnel|local) return 0 ;; *) return 1 ;; esac; }
is_port()    { [[ $1 =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
is_pubkey()  { [[ $1 =~ ^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)\ [A-Za-z0-9+/]+=*(\ .*)?$ ]]; }
is_token()   { [[ $1 =~ ^[A-Za-z0-9_=+/.-]{20,}$ ]]; }
is_password(){ [ "${#1}" -ge 8 ]; }
root_has_key() {
  [ -r /root/.ssh/authorized_keys ] && grep -Eq '(ssh-(rsa|ed25519)|ecdsa-sha2-nistp[0-9]+|sk-[a-z0-9@.-]+) [A-Za-z0-9+/]{20,}' /root/.ssh/authorized_keys
}

# apt may be busy right after first boot (unattended-upgrades, cloud-init): wait for the lock
APT_OPTS=(-o DPkg::Lock::Timeout=600)

# ---- state -----------------------------------------------------------------------
USER_NAME=${VSK_USER:-}; DOMAIN=${VSK_DOMAIN:-}; EMAIL=${VSK_EMAIL:-}
LOGS_SUB=${VSK_LOGS_SUBDOMAIN:-}; TIMEZONE=${VSK_TIMEZONE:-}; SWAP=${VSK_SWAP:-}
SSH_KEY_ARG=${VSK_SSH_KEY:-}; PW_FILE=${VSK_DOZZLE_PASSWORD_FILE:-}; MODE=${VSK_MODE:-}
TOKEN_FILE=${VSK_TUNNEL_TOKEN_FILE:-}; NO_APPS=${VSK_NO_APPS:-0}; DRY_RUN=${VSK_DRY_RUN:-0}; YES=${VSK_YES:-0}
SSH_PORT=${VSK_SSH_PORT:-22}; REPO_URL=${VSK_REPO_URL:-$VSK_REPO_URL_DEFAULT}; REF=${VSK_REF:-$VSK_REF_DEFAULT}
INSTALL_DIR=${VSK_INSTALL_DIR:-/opt/vps-starter-kit}; DOZZLE_USER=${VSK_DOZZLE_USER:-admin}
LOGS_HOST=""; SSH_KEY_TEXT=""; DOZZLE_PW=""; TUNNEL_TOKEN=""; OS_ID=""; OS_VERSION=""

parse_args() {
  while [ $# -gt 0 ]; do
    case $1 in
      --user|--domain|--email|--logs-subdomain|--timezone|--swap|--ssh-key|--dozzle-password-file|--mode|--tunnel-token-file)
        [ $# -ge 2 ] || die "$1 needs a value"
        case $1 in
          --user) USER_NAME=$2 ;; --domain) DOMAIN=$2 ;; --email) EMAIL=$2 ;; --logs-subdomain) LOGS_SUB=$2 ;;
          --timezone) TIMEZONE=$2 ;; --swap) SWAP=$2 ;; --ssh-key) SSH_KEY_ARG=$2 ;;
          --dozzle-password-file) PW_FILE=$2 ;; --mode) MODE=$2 ;; --tunnel-token-file) TOKEN_FILE=$2 ;;
        esac
        shift ;;
      --no-apps) NO_APPS=1 ;;
      --dry-run) DRY_RUN=1 ;;
      --yes|-y) YES=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage; die "unknown option: $1" ;;
    esac
    shift
  done
}

# ---- checks ----------------------------------------------------------------------
check_os() {
  [ -r /etc/os-release ] || die "Not supported: cannot read /etc/os-release. This installer supports Ubuntu 22.04/24.04 and Debian 12."
  OS_ID=$(. /etc/os-release && printf '%s' "${ID:-unknown}")
  OS_VERSION=$(. /etc/os-release && printf '%s' "${VERSION_ID:-unknown}")
  local pretty
  pretty=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-$ID $VERSION_ID}")
  case "$OS_ID:$OS_VERSION" in
    ubuntu:22.04|ubuntu:24.04|debian:12) ;;
    *) die "Not supported: $pretty. This installer supports Ubuntu 22.04/24.04 and Debian 12 (amd64/arm64) only. Nothing was changed." ;;
  esac
  command -v dpkg >/dev/null 2>&1 || die "Not supported: dpkg not found. Nothing was changed."
  local arch
  arch=$(dpkg --print-architecture)
  case $arch in
    amd64|arm64) ;;
    *) die "Not supported: architecture '$arch' (need 64-bit amd64 or arm64; 32-bit Raspberry Pi OS is not supported). Nothing was changed." ;;
  esac
  log "detected $pretty ($arch)"
}

check_root() {
  [ "$(id -u)" -eq 0 ] || [ "$DRY_RUN" = 1 ] || die "Run as root:  curl -fsSL <url> | sudo bash   (or: sudo ./install.sh)"
}

setup_tty() {
  if [ "$YES" = 1 ]; then return 0; fi
  if [ -t 0 ]; then exec 3<&0
  elif ( : </dev/tty ) 2>/dev/null; then exec 3</dev/tty
  else die "No terminal available for questions. Re-run with --yes and the flags (see --help)."
  fi
}

# ---- prompts (fd 3 is the terminal) ----------------------------------------------
# ask VAR PROMPT DEFAULT VALIDATOR
ask() {
  local __v=$1 prompt=$2 def=${3-} validator=${4-} ans
  while :; do
    if [ -n "$def" ]; then printf '%s [%s]: ' "$prompt" "$def" >&2; else printf '%s: ' "$prompt" >&2; fi
    IFS= read -r -u 3 ans || die "input closed"
    ans=${ans:-$def}
    if [ -n "$ans" ] && { [ -z "$validator" ] || "$validator" "$ans"; }; then printf -v "$__v" '%s' "$ans"; return 0; fi
    say "  not a valid value, try again"
  done
}
# ask_secret VAR PROMPT VALIDATOR CONFIRM(0/1)
ask_secret() {
  local __v=$1 prompt=$2 validator=${3-} confirm=${4:-0} a b
  while :; do
    printf '%s: ' "$prompt" >&2; IFS= read -r -s -u 3 a || die "input closed"; say ""
    if [ -z "$a" ] || { [ -n "$validator" ] && ! "$validator" "$a"; }; then say "  not a valid value (passwords need 8+ characters), try again"; continue; fi
    if [ "$confirm" = 1 ]; then
      printf 'Repeat: ' >&2; IFS= read -r -s -u 3 b || die "input closed"; say ""
      [ "$a" = "$b" ] || { say "  did not match, try again"; continue; }
    fi
    printf -v "$__v" '%s' "$a"; return 0
  done
}

read_first_line() { local l; IFS= read -r l <"$1" || true; printf '%s' "${l%$'\r'}"; }

# ---- resolve inputs --------------------------------------------------------------
interactive() { [ "$YES" != 1 ]; }

resolve_inputs() {
  local missing=() err_list

  # mode
  if [ -z "$MODE" ]; then if interactive; then ask MODE "Mode: public (open ports), tunnel (Cloudflare Tunnel), local (home/LAN)" public is_mode; else MODE=public; fi; fi
  is_mode "$MODE" || die "invalid --mode '$MODE' (public|tunnel|local)"

  # domain
  if [ -z "$DOMAIN" ]; then
    if interactive; then
      if [ "$MODE" = local ]; then ask DOMAIN "Domain or IP for this server (e.g. app.home.arpa or 203.0.113.10)" "" is_host
      else ask DOMAIN "Domain (e.g. example.com)" "" is_host; fi
    else missing+=("--domain (VSK_DOMAIN)"); fi
  fi
  if [ -n "$DOMAIN" ]; then is_host "$DOMAIN" || die "invalid --domain '$DOMAIN'"; fi
  if is_ipv4 "${DOMAIN:-x}" && [ "$MODE" != local ]; then die "--domain must be a hostname in $MODE mode (an IP address only works with --mode local)"; fi

  # logs host
  if [ -n "$DOMAIN" ]; then
    if is_ipv4 "$DOMAIN"; then
      LOGS_HOST="$DOMAIN:8081"
    else
      if [ -z "$LOGS_SUB" ] && interactive; then ask LOGS_SUB "Logs hostname" "logs.$DOMAIN" is_host; fi
      LOGS_SUB=${LOGS_SUB:-logs}
      is_host "$LOGS_SUB" || die "invalid --logs-subdomain '$LOGS_SUB'"
      if [[ $LOGS_SUB == *.* ]]; then LOGS_HOST=$LOGS_SUB; else LOGS_HOST="$LOGS_SUB.$DOMAIN"; fi
    fi
  fi

  # email (only Let's Encrypt needs a real one)
  if [ "$MODE" = public ]; then
    if [ -z "$EMAIL" ]; then if interactive; then ask EMAIL "Email for Let's Encrypt notices" "" is_email; else missing+=("--email (VSK_EMAIL)"); fi; fi
    [ -z "$EMAIL" ] || is_email "$EMAIL" || die "invalid --email '$EMAIL'"
  else
    EMAIL=${EMAIL:-you@example.com}
    is_email "$EMAIL" || die "invalid --email '$EMAIL'"
  fi

  # Dozzle password
  if [ -n "$PW_FILE" ]; then
    [ -r "$PW_FILE" ] || die "cannot read --dozzle-password-file: $PW_FILE"
    DOZZLE_PW=$(read_first_line "$PW_FILE")
    is_password "$DOZZLE_PW" || die "Dozzle password in $PW_FILE must be at least 8 characters"
  elif interactive; then ask_secret DOZZLE_PW "Dozzle (logs) password, 8+ characters" is_password 1
  else missing+=("--dozzle-password-file (VSK_DOZZLE_PASSWORD_FILE)"); fi

  # admin user, time zone, swap
  if [ -z "$USER_NAME" ]; then if interactive; then ask USER_NAME "Admin user name" admin is_user; else USER_NAME="admin"; fi; fi
  is_user "$USER_NAME" || die "invalid --user '$USER_NAME'"
  if [ -z "$TIMEZONE" ]; then if interactive; then ask TIMEZONE "Time zone" UTC is_tz; else TIMEZONE=UTC; fi; fi
  is_tz "$TIMEZONE" || die "invalid --timezone '$TIMEZONE'"
  if [ -z "$SWAP" ]; then if interactive; then ask SWAP "Swap size (0 = none)" 2G is_swap; else SWAP=2G; fi; fi
  is_swap "$SWAP" || die "invalid --swap '$SWAP' (e.g. 2G, 512M, 0)"
  [[ $DOZZLE_USER =~ ^[A-Za-z0-9._-]{1,32}$ ]] || die "invalid VSK_DOZZLE_USER (letters, digits, . _ - only)"
  is_port "$SSH_PORT" || die "invalid VSK_SSH_PORT '$SSH_PORT'"

  # SSH key
  if [ -n "$SSH_KEY_ARG" ]; then
    if [ -f "$SSH_KEY_ARG" ]; then SSH_KEY_TEXT=$(grep -Em1 '^(ssh-|ecdsa-|sk-)' "$SSH_KEY_ARG" || true); else SSH_KEY_TEXT=$SSH_KEY_ARG; fi
    is_pubkey "$SSH_KEY_TEXT" || die "--ssh-key is not a valid public key (expected a .pub file or a line like 'ssh-ed25519 AAAA... comment')"
  elif root_has_key; then
    log "root already has an SSH key; it will be copied to $USER_NAME"
  elif interactive; then
    say "root has no SSH key, so the server would have no way in once passwords are disabled."
    ask SSH_KEY_TEXT "Paste your SSH PUBLIC key (the line from your .pub file)" "" is_pubkey
  else missing+=("--ssh-key (VSK_SSH_KEY): root has no authorized_keys"); fi

  # tunnel token
  if [ "$MODE" = tunnel ]; then
    if [ -n "$TOKEN_FILE" ]; then
      [ -r "$TOKEN_FILE" ] || die "cannot read --tunnel-token-file: $TOKEN_FILE"
      TUNNEL_TOKEN=$(read_first_line "$TOKEN_FILE")
      is_token "$TUNNEL_TOKEN" || die "the tunnel token in $TOKEN_FILE does not look like a Cloudflare tunnel token"
    elif interactive; then ask_secret TUNNEL_TOKEN "Cloudflare tunnel token (hidden)" is_token 0
    else missing+=("--tunnel-token-file (VSK_TUNNEL_TOKEN_FILE)"); fi
  fi

  if [ ${#missing[@]} -gt 0 ]; then
    err_list=$(printf '\n  - %s' "${missing[@]}")
    die "missing required values with --yes:$err_list"
  fi
}

# ---- network sanity check (public mode) -------------------------------------------
check_public_address() {
  [ "$MODE" = public ] && [ "${VSK_SKIP_IP_CHECK:-0}" != 1 ] || return 0
  command -v curl >/dev/null 2>&1 || { say "  (address check skipped: curl not installed yet)"; return 0; }
  local own pub
  own=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}' || true)
  [ -n "$own" ] || own=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
  pub=$(curl -fsS4 --max-time 5 https://api.ipify.org 2>/dev/null || true)
  if [ -z "$pub" ] || [ -z "$own" ]; then say "  (could not determine this server's public address; skipping check)"; return 0; fi
  if [ "$own" = "$pub" ]; then say "  address check: server's own address = public address ($pub). Good."; return 0; fi
  warn "this server's own address ($own) differs from its public address ($pub)."
  if [[ $own =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then
    warn "$own is in 100.64.0.0/10: that is CGNAT - the internet cannot reach you, and port forwarding will not help."
    warn "Use --mode tunnel (Cloudflare Tunnel). I will NOT switch modes for you."
  else
    say "      On AWS, Google Cloud, Azure and Oracle this is normal (the provider maps a public IP to the private one) -"
    say "      just open the ports in the provider firewall. At home or behind a router it means NAT: you need port"
    say "      forwarding, or --mode tunnel (works behind NAT and CGNAT). I will NOT switch modes for you."
  fi
}

# ---- summary ---------------------------------------------------------------------
print_summary() {
  local keysrc="root's existing authorized_keys"
  [ -z "$SSH_KEY_TEXT" ] || keysrc="provided key (${SSH_KEY_TEXT%% *}, ...${SSH_KEY_TEXT: -12})"
  say ""
  say "${C_BLD}Plan${C_OFF}"
  say "  mode            : $MODE"
  say "  domain          : $DOMAIN"
  say "  logs host       : $LOGS_HOST   (Dozzle, user '$DOZZLE_USER', password: hidden)"
  [ "$MODE" != public ] || say "  Let's Encrypt   : $EMAIL"
  [ "$MODE" != tunnel ] || say "  tunnel token    : (hidden)"
  say "  admin user      : $USER_NAME  (sudo + docker, SSH key only; key from $keysrc)"
  say "  SSH port        : $SSH_PORT"
  say "  time zone / swap: $TIMEZONE / $SWAP"
  say "  example app     : $([ "$NO_APPS" = 1 ] && echo no || echo yes)"
  say "  install dir     : $INSTALL_DIR   ($REPO_URL @ $REF)"
  say ""
  say "This will: install packages, create the user, turn OFF root and password SSH login, enable ufw,"
  say "fail2ban and automatic security updates, install Docker, and start Caddy + Dozzle."
  check_public_address
  say ""
}

confirm() {
  [ "$YES" != 1 ] || return 0
  local ans
  printf 'Proceed? Nothing has been changed yet. [y/N]: ' >&2
  IFS= read -r -u 3 ans || die "input closed"
  case $ans in y|Y|yes|YES) ;; *) say "Aborted. Nothing was changed."; exit 1 ;; esac
}

# ---- doing things ----------------------------------------------------------------
install_prereqs() {
  local pkgs=(ca-certificates curl git openssh-client)
  [ "$OS_ID" != debian ] || pkgs+=(sudo ufw)
  log "installing prerequisites: ${pkgs[*]}"
  export DEBIAN_FRONTEND=noninteractive
  apt-get "${APT_OPTS[@]}" update -qq >/dev/null
  apt-get "${APT_OPTS[@]}" install -y -qq "${pkgs[@]}" >/dev/null
}

fetch_repo() {
  [[ $REPO_URL != *OWNER* ]] || die "REPO_URL still contains the OWNER placeholder: set VSK_REPO_URL (or use a release copy of install.sh)"
  local g=(git -c "safe.directory=$INSTALL_DIR")
  if [ -d "$INSTALL_DIR/.git" ]; then
    log "updating $INSTALL_DIR to $REF"
    [ -z "$("${g[@]}" -C "$INSTALL_DIR" status --porcelain --untracked-files=no)" ] ||
      die "$INSTALL_DIR has local changes to tracked files; commit or discard them first"
    "${g[@]}" -C "$INSTALL_DIR" fetch --quiet --depth 1 origin "$REF"
    "${g[@]}" -C "$INSTALL_DIR" checkout --quiet --detach FETCH_HEAD
  else
    [ ! -e "$INSTALL_DIR" ] || [ -z "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ] || die "$INSTALL_DIR exists and is not a git checkout"
    log "cloning $REPO_URL ($REF) to $INSTALL_DIR"
    git clone --quiet --depth 1 --branch "$REF" "$REPO_URL" "$INSTALL_DIR"
  fi
}

# write_secret_file PATH OWNER  < content   (mode 600, created atomically)
write_secret_file() {
  local path=$1 owner=$2 tmp
  tmp=$(umask 077; mktemp)
  cat >"$tmp"
  install -m 600 -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path"
  rm -f "$tmp"
}

write_config() {
  local keyline=""
  if [ -n "$SSH_KEY_TEXT" ]; then
    install -d -m 700 /root/.ssh
    printf '%s\n' "$SSH_KEY_TEXT" | write_secret_file /root/.ssh/vsk-admin.pub root:root
    ssh-keygen -l -f /root/.ssh/vsk-admin.pub >/dev/null 2>&1 || die "the SSH public key you gave is not valid (ssh-keygen rejected it); nothing was locked down"
    keyline="SSH_KEY_FILE=/root/.ssh/vsk-admin.pub"
  fi
  {
    printf 'ADMIN_USER=%s\nTIMEZONE=%s\nSWAP_SIZE=%s\nSSH_PORT=%s\nMODE=%s\n' "$USER_NAME" "$TIMEZONE" "$SWAP" "$SSH_PORT" "$MODE"
    [ -z "$keyline" ] || printf '%s\n' "$keyline"
  } | write_secret_file "$INSTALL_DIR/config.env" root:root
}

write_caddy_env() {
  local hashline app_dom logs_dom tls="" compose=""
  hashline=$(printf '%s\n' "$DOZZLE_PW" | bash "$INSTALL_DIR/scripts/dozzle-password.sh" --stdin)
  DOZZLE_PW=""; unset DOZZLE_PW      # plain text is gone from this point on
  case $MODE in
    public) app_dom=$DOMAIN; logs_dom=$LOGS_HOST ;;
    tunnel) app_dom="http://$DOMAIN"; logs_dom="http://$LOGS_HOST"; compose="docker-compose.yml:docker-compose.tunnel.yml" ;;
    local)
      if is_ipv4 "$DOMAIN"; then
        app_dom="http://$DOMAIN"; logs_dom="http://$LOGS_HOST"; compose="docker-compose.yml:docker-compose.http-ip.yml"
      else
        app_dom=$DOMAIN; logs_dom=$LOGS_HOST; tls="tls internal"
      fi ;;
  esac
  {
    printf '# Written by install.sh. Secrets: keep this file out of git (it is git-ignored).\n'
    printf "ACME_EMAIL=%s\nLOGS_DOMAIN=%s\nAPP_DOMAIN=%s\nDOZZLE_USER=%s\n" "$EMAIL" "$logs_dom" "$app_dom" "$DOZZLE_USER"
    printf '%s\n' "$hashline"
    printf 'TLS_DIRECTIVE=%s\n' "$tls"
    [ -z "$compose" ] || printf 'COMPOSE_FILE=%s\n' "$compose"
  } | write_secret_file "$INSTALL_DIR/caddy/.env" "$USER_NAME:$USER_NAME"
}

compose_up() { # compose_up DIR
  log "starting $(basename "$1")"
  ( cd "$1" && docker compose up -d --wait --wait-timeout 180 ) >&2
}

next_steps() {
  local ip_hint="<server-address>"
  say ""
  say "${C_BLD}Done.${C_OFF} Next steps:"
  say ""
  say "  1. ${C_BLD}Test SSH from a SECOND terminal before you log out:${C_OFF}"
  say "       ssh$([ "$SSH_PORT" = 22 ] || printf ' -p %s' "$SSH_PORT") $USER_NAME@$ip_hint"
  say "     If it fails, keep this session open and see README 'Lockout recovery'."
  case $MODE in
    public)
      say "  2. DNS: create A records pointing at this server's public IP:"
      say "       $DOMAIN        ->  <server public IP>"
      say "       $LOGS_HOST     ->  <server public IP>"
      say "     (Cloudflare: set them to 'DNS only' - grey cloud - unless SSL mode is Full (strict).)"
      say "  3. Provider firewall: open TCP 22, 80, 443 and UDP 443 (AWS/Oracle/Google/Azure/Hetzner/... - see README)."
      say "     Check from your own computer:  curl -I https://$LOGS_HOST   (expect 401 = Dozzle asks for a password)"
      say "                                    curl -I https://$DOMAIN" ;;
    tunnel)
      say "  2. In Cloudflare Zero Trust > Networks > Tunnels > your tunnel > Public hostnames, add:"
      say "       $DOMAIN        ->  HTTP  caddy:80"
      say "       $LOGS_HOST     ->  HTTP  caddy:80"
      say "     No inbound ports are needed; ufw allows SSH only."
      say "     Check:  curl -I https://$LOGS_HOST   (expect 401)" ;;
    local)
      if is_ipv4 "$DOMAIN"; then
        say "  2. Open  http://$DOMAIN  (app)  and  http://$LOGS_HOST  (logs, asks for the password)."
      else
        say "  2. Point $DOMAIN and $LOGS_HOST at this machine (router DNS or /etc/hosts)."
        say "     HTTPS uses Caddy's internal CA; to trust it, export its root certificate:"
        say "       docker exec caddy cat /data/caddy/pki/authorities/local/root.crt > caddy-root.crt"
      fi ;;
  esac
  say ""
  say "  Add apps, users and recovery steps: $INSTALL_DIR/README.md"
}

do_install() {
  install_prereqs
  fetch_repo
  [ -f "$INSTALL_DIR/bootstrap.sh" ] || die "$INSTALL_DIR/bootstrap.sh missing after clone"
  write_config
  bash "$INSTALL_DIR/bootstrap.sh" --config "$INSTALL_DIR/config.env"
  if [ ! -f /etc/ssh/sshd_config.d/00-hardening.conf ]; then
    warn "SSH was NOT hardened (no usable SSH key reached the admin user). Fix that, then re-run this installer."
  fi
  write_caddy_env
  [ -f "$INSTALL_DIR/apps/example-app/.env" ] ||
    install -m 600 -o "$USER_NAME" -g "$USER_NAME" "$INSTALL_DIR/apps/example-app/.env.example" "$INSTALL_DIR/apps/example-app/.env"
  if [ "$MODE" = tunnel ]; then
    printf 'TUNNEL_TOKEN=%s\n' "$TUNNEL_TOKEN" | write_secret_file "$INSTALL_DIR/cloudflared/.env" "$USER_NAME:$USER_NAME"
    TUNNEL_TOKEN=""; unset TUNNEL_TOKEN
  fi
  if [ "$MODE" = local ] && is_ipv4 "$DOMAIN"; then ufw allow 8081/tcp >/dev/null; fi
  chown -R "$USER_NAME:$USER_NAME" "$INSTALL_DIR"

  compose_up "$INSTALL_DIR/caddy"
  compose_up "$INSTALL_DIR/dozzle"
  [ "$NO_APPS" = 1 ] || compose_up "$INSTALL_DIR/apps/example-app"
  if [ "$MODE" = tunnel ]; then
    log "starting cloudflared"
    ( cd "$INSTALL_DIR/cloudflared" && docker compose up -d ) >&2
    sleep 8
    [ "$(docker inspect -f '{{.State.Running}}' cloudflared-cloudflared-1 2>/dev/null)" = true ] ||
      warn "cloudflared is not staying up - check the token: cd $INSTALL_DIR/cloudflared && docker compose logs"
  fi
  next_steps
  [ "$MODE" != public ] || [ "$DRY_RUN" = 1 ] || check_public_address
}

dry_run_plan() {
  say "${C_BLD}DRY RUN${C_OFF} - nothing is changed. The real run would:"
  say "  1. apt-get install ca-certificates curl git openssh-client$([ "$OS_ID" = debian ] && echo ' sudo ufw')"
  say "  2. git clone $REPO_URL ($REF) -> $INSTALL_DIR"
  say "  3. write $INSTALL_DIR/config.env and run bootstrap.sh (user, SSH hardening, ufw, fail2ban, upgrades, Docker, network 'web')"
  say "  4. hash the Dozzle password and write $INSTALL_DIR/caddy/.env (mode 600)"
  say "  5. docker compose up -d: caddy, dozzle$([ "$NO_APPS" = 1 ] || echo ', example-app')$([ "$MODE" = tunnel ] && echo ', cloudflared')"
}

main() {
  parse_args "$@"
  check_os
  check_root
  setup_tty
  resolve_inputs
  print_summary
  if [ "$DRY_RUN" = 1 ]; then dry_run_plan; exit 0; fi
  confirm
  do_install
}

main "$@"
