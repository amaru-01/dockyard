# vps-starter-kit

A small, hardened Docker server template. One command turns a fresh Ubuntu or Debian VPS into:

- **one sudo user**, SSH **keys only** (root login and passwords off)
- **ufw** firewall, **fail2ban** on SSH, **unattended security upgrades**
- **Docker** from Docker's official repo, log files capped at 10 MB x 3, and a shared network called `web`
- **Caddy** in front of everything: automatic HTTPS, one Compose project per app behind it
- **Dozzle** (live container logs) behind a password
- optional **Cloudflare Tunnel** mode for servers that cannot open ports (home, CGNAT)

It is plain bash and Docker Compose. Read it before you run it - it is short.

> **Status:** first release, not yet battle-tested on every provider. See [What can't be tested in containers](#what-cant-be-tested-in-containers).

## Requirements

| | |
|---|---|
| OS | Ubuntu 22.04 or 24.04, Debian 12. Anything else stops with "not supported" |
| CPU | amd64 or arm64 (64-bit only). Raspberry Pi OS **64-bit**: should work, lightly tested. 32-bit: not supported |
| Size | 1 GB RAM is enough for the starter stack (Caddy + Dozzle + example app use under 300 MB); add swap if you run more |
| Access | root (or sudo) on the server, and an **SSH key pair** on your computer (`ssh-keygen -t ed25519` if you have none) |
| Network | Public mode: a domain you control and ports 80/443 reachable. Tunnel mode: a free Cloudflare account and a domain on it. Local mode: nothing |

## Quick start (public server with a domain)

1. **DNS.** Create two **A records** pointing at the server's public IP (use `203.0.113.10`-style addresses from your provider):
   `example.com` and `logs.example.com`.
   If the domain is on **Cloudflare**, set both records to **DNS only** (grey cloud) - unless you set SSL/TLS mode to **Full (strict)**. With the orange cloud on and the default "Flexible" mode you get redirect loops, because Cloudflare talks plain HTTP to your server.
2. **Run the installer** as root on the server. It asks a few questions (admin user, domain, email, a Dozzle password, time zone, swap, your SSH public key if root has none), shows a summary, and asks **before changing anything**:
   ```bash
   curl -fsSL https://raw.githubusercontent.com/<owner>/vps-starter-kit/main/install.sh | sudo bash
   ```
   Prefer to read it first? See [Safer install route](#safer-install-route).
3. **Test the login from a SECOND terminal, before you log out of the first one:**
   ```bash
   ssh admin@203.0.113.10
   ```
   Only when that works, close the original session. If it does not, see [Lockout recovery](#lockout-recovery).
4. **Open your provider's firewall** for TCP 22, 80, 443 and UDP 443 ([details per provider](#provider-firewalls)) and check from your own computer:
   ```bash
   curl -I https://logs.example.com    # 401 = Dozzle is asking for its password. Good.
   curl -I https://example.com         # 200 = the example app
   ```

### Non-interactive install

Every question is a flag (and a `VSK_*` environment variable). With `--yes` nothing is asked and anything missing fails with a list of what is missing:

```bash
echo 'a-long-password' > /root/dozzle.pw && chmod 600 /root/dozzle.pw
curl -fsSL https://raw.githubusercontent.com/<owner>/vps-starter-kit/main/install.sh | sudo bash -s -- \
  --yes --domain example.com --email you@example.com \
  --dozzle-password-file /root/dozzle.pw --timezone UTC --swap 2G
shred -u /root/dozzle.pw
```

| Flag | Env var | Default | |
|---|---|---|---|
| `--user NAME` | `VSK_USER` | `admin` | admin user to create |
| `--domain DOMAIN` | `VSK_DOMAIN` | - (required) | main domain; app is served here |
| `--email ADDRESS` | `VSK_EMAIL` | - (public mode: required) | Let's Encrypt contact |
| `--logs-subdomain LABEL` | `VSK_LOGS_SUBDOMAIN` | `logs` | gives `logs.<domain>`; a full hostname is also accepted |
| `--timezone TZ` | `VSK_TIMEZONE` | `UTC` | |
| `--swap SIZE` | `VSK_SWAP` | `2G` | `0` for none (skipped inside containers) |
| `--ssh-key FILE\|KEY` | `VSK_SSH_KEY` | - | needed only if root has no `authorized_keys` |
| `--dozzle-password-file F` | `VSK_DOZZLE_PASSWORD_FILE` | - (required) | first line is the password, 8+ characters |
| `--mode public\|tunnel\|local` | `VSK_MODE` | `public` | see [Modes](#modes) |
| `--tunnel-token-file F` | `VSK_TUNNEL_TOKEN_FILE` | - | tunnel mode only |
| `--no-apps` | `VSK_NO_APPS=1` | | do not start the example app |
| `--dry-run` | `VSK_DRY_RUN=1` | | print the plan, change nothing |
| `--yes` | `VSK_YES=1` | | no questions |

Environment-only: `VSK_SSH_PORT` (default 22), `VSK_REPO_URL`, `VSK_REF`, `VSK_INSTALL_DIR` (default `/opt/vps-starter-kit`).

## Safer install route

Piping a script from the internet into a root shell means trusting the host of that script. Alternatives, safest last:

```bash
# 1. Download, read, then run
curl -fsSLo install.sh https://raw.githubusercontent.com/<owner>/vps-starter-kit/main/install.sh
less install.sh
sudo bash install.sh

# 2. Verify a release: each GitHub release attaches install.sh and install.sh.sha256 (the
#    release copy is pinned to that release's tag)
curl -fsSLO https://github.com/<owner>/vps-starter-kit/releases/download/<tag>/install.sh
curl -fsSLO https://github.com/<owner>/vps-starter-kit/releases/download/<tag>/install.sh.sha256
sha256sum -c install.sh.sha256
sudo bash install.sh

# 3. Clone it and run the pieces yourself
sudo apt-get install -y git
sudo git clone https://github.com/<owner>/vps-starter-kit.git /opt/vps-starter-kit
cd /opt/vps-starter-kit
sudo cp config.env.example config.env && sudo nano config.env
sudo ./bootstrap.sh --dry-run     # shows every change, makes none
sudo ./bootstrap.sh
```

The installer is wrapped in one function that runs on the last line, so a half-finished download does nothing.

## Modes

| | public | tunnel | local |
|---|---|---|---|
| For | a VPS with a public IP | home server, CGNAT, no open ports | LAN / testing |
| ufw opens | SSH, 80, 443/tcp, 443/udp | **SSH only** | SSH, 80, 443 (and 8081 for IP mode) |
| TLS | Let's Encrypt via Caddy | Cloudflare terminates TLS; Caddy speaks plain HTTP inside `web` | Caddy's internal CA (`tls internal`), or plain HTTP by IP |
| Caddy host ports | 80, 443, 443/udp | none | 80, 443 |

**public** - the default. The installer compares the server's own address with its public address (via `api.ipify.org`). If they differ it warns and suggests tunnel mode. On AWS, Google Cloud, Azure and Oracle that difference is normal (the provider maps a public IP onto a private one); at home it means you are behind NAT or CGNAT. It never switches modes by itself.

**tunnel** - Cloudflare Tunnel. `cloudflared` opens an *outbound* connection, so no inbound ports are needed and it works behind CGNAT. In Cloudflare Zero Trust create a tunnel, copy its token (put it in a file and pass `--tunnel-token-file`, or paste it at the hidden prompt), then add public hostnames `example.com` and `logs.example.com` -> **HTTP** -> `caddy:80`. The token lives only in `cloudflared/.env` (mode 600, git-ignored) and is never printed.

**local** - `--domain app.home.arpa` gives HTTPS from Caddy's internal CA (export `caddy_data`'s root certificate and trust it on your devices: `docker exec caddy cat /data/caddy/pki/authorities/local/root.crt`). `--domain 192.168.1.50` (an IP) serves the app on `http://<ip>` and the logs on `http://<ip>:8081`.

## Running at home

A home server needs the internet to reach it. Two obstacles:

- **Port forwarding.** In your router, forward TCP 80 and 443 (and UDP 443 for HTTP/3) to the server's LAN address; give the server a fixed LAN address (DHCP reservation). Do **not** forward port 22 unless you need remote SSH. Your public IP changes, so use a dynamic-DNS name or Cloudflare's API to keep the A record current.
- **CGNAT** (carrier-grade NAT). Many ISPs, mobile and satellite connections share one public address between customers, so forwarding on *your* router cannot work. **How to tell:** look at the WAN/Internet address on your router's status page and compare it with what `curl https://api.ipify.org` prints on any device at home. If they differ, or the WAN address starts with `100.64.` to `100.127.` (the range reserved for CGNAT), you are behind CGNAT. Some ISPs also simply block inbound 80/443 on residential lines.

**Why the tunnel avoids both:** the server dials *out* to Cloudflare and visitors reach Cloudflare, which sends requests back down that existing connection. Nothing needs to reach your router, so there is no port to forward and no public address to have. Use `--mode tunnel`.

## Provider firewalls

ufw on the server is only half of it. Many providers filter traffic *before* it reaches your server, and by default usually allow only SSH. Open **TCP 22, 80, 443 and UDP 443** (UDP 443 is HTTP/3; the site works without it). In tunnel mode you only need 22.

| Provider | Where |
|---|---|
| **AWS EC2** | Security group attached to the instance: add inbound rules for 80, 443 (TCP) and 443 (UDP) |
| **AWS Lightsail** | Instance -> Networking -> IPv4 Firewall: add HTTP (80), HTTPS (443) and a custom UDP 443 rule |
| **Oracle Cloud** | **Two layers.** (1) VCN -> Security Lists (or the NSG): add ingress rules for 80/443. (2) The Ubuntu/Oracle images ship **iptables rules inside the VM** that reject everything except SSH, ahead of ufw's rules. Insert accepts for 80/443 (`sudo iptables -I INPUT 5 -p tcp --dport 80 -j ACCEPT`, same for 443, `-p udp` for 443) and save with `sudo netfilter-persistent save`. Check with `sudo iptables -L INPUT -n --line-numbers` |
| **Google Cloud** | VPC network -> Firewall rules: create an ingress rule allowing `tcp:80,443` and `udp:443` (e.g. via the `http-server`/`https-server` network tags) |
| **Azure** | The VM's Network Security Group -> Inbound security rules: allow 80, 443 TCP and 443 UDP |
| **Hetzner / DigitalOcean / Vultr / Linode** | Only if you attached an optional **Cloud Firewall** to the server: add the same inbound rules. With none attached, nothing to do |
| **Most budget hosts** | No provider firewall at all - ufw is the only one |

After opening ports, test from **another network** (your phone's mobile data works): `curl -I https://logs.example.com`.

## Add or update an app

One app = one folder with its own `docker-compose.yml`, joined to the shared `web` network. Caddy reaches it by service name; the app publishes **no ports**.

```bash
cd /opt/vps-starter-kit
cp -r apps/example-app apps/myapp && cd apps/myapp
cp .env.example .env && nano .env           # secrets live here, never in git
nano docker-compose.yml                     # name:, service name (must be unique on `web`!), image, port, limits
docker compose up -d
```

Then tell Caddy about it. Create `caddy/sites/myapp.caddy`:

```
myapp.example.com {
	encode zstd gzip
	reverse_proxy myapp:3000
}
```

(Tunnel mode: write the site as `http://myapp.example.com`, and add it as a public hostname in Cloudflare -> `caddy:80`. Local mode with internal TLS: add a `tls internal` line inside the block.) Add a DNS record for `myapp.example.com`, then reload Caddy without downtime:

```bash
cd /opt/vps-starter-kit/caddy
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

**Update an app:** `cd apps/myapp && docker compose pull && docker compose up -d`.
**Update Caddy/Dozzle:** the same, in `caddy/` or `dozzle/`.
**Update the kit itself:** re-run the installer (it is idempotent; it regenerates `caddy/.env` from your answers, so have the Dozzle password ready, and leaves your apps' `.env` files alone), or `cd /opt/vps-starter-kit && git fetch && git checkout <tag> && sudo ./bootstrap.sh`.
**Change the Dozzle password:** `scripts/dozzle-password.sh`, paste the printed line over `DOZZLE_HASH=` in `caddy/.env`, then `docker compose up -d` in `caddy/`.

## Users

All scripts run as root (`sudo`), accept `--dry-run`, and are safe to repeat.

```bash
# A teammate: SSH key login, in the docker group
sudo scripts/add-user.sh alice /path/to/alice.pub
sudo scripts/add-user.sh alice /path/to/alice.pub --sudo        # also passwordless sudo
sudo scripts/add-user.sh alice /path/to/alice.pub --no-docker   # no docker access

# A service account that owns /opt/myapp: no password, no shell, no SSH
sudo scripts/add-service-user.sh myapp

# Remove (asks you to type the name; keeps the home dir unless --purge)
sudo scripts/remove-user.sh alice
```

`remove-user.sh` refuses to remove root, system accounts, yourself, or the last sudo user.

**Membership of the `docker` group is root-equivalent**: anyone in it can start a container that mounts `/` and do anything. Add only people you would trust with root.

## Lockout recovery

If SSH stops working (wrong key, a typo in `SSH_PORT`, a provider firewall that does not allow your new port):

1. Open your provider's **web console / VNC / serial console** (every provider has one) and log in. Cloud images often have no root password: use the provider's "reset password" or "rescue mode" feature, or log in as the admin user if you can.
2. Undo the SSH hardening and reload:
   ```bash
   sudo rm /etc/ssh/sshd_config.d/00-hardening.conf
   sudo systemctl reload ssh      # or: sudo systemctl restart ssh
   ```
   Root and password logins are then allowed again (if root has a password and you want it).
3. Other levers: `sudo ufw disable` (firewall off), `sudo fail2ban-client unban --all` (after too many failed logins), `sudo ufw allow 22/tcp`.
4. Fix the cause (add your key with `scripts/add-user.sh`, correct `config.env`), then run `sudo ./bootstrap.sh` again.

`bootstrap.sh` refuses to disable root/password SSH unless the admin user has at least one valid key, and it validates the SSH config with `sshd -t` before applying it. In the worst case it leaves SSH alone and says `SSH NOT hardened`.

## Security notes

- **`docker` group = root.** See above. The admin user is in it, too.
- **sudo has no password.** The admin account has no password at all (key login only), so `bootstrap.sh` grants passwordless sudo (`/etc/sudoers.d/90-vsk-<user>`) - like most cloud images do. Set `SUDO_NOPASSWD=no` in `config.env` if you would rather set a password yourself with `passwd`.
- **Keep `.env` out of git.** `.env`, `config.env`, `*.bak` and `cloudflared/.env` are in `.gitignore`; only `*.env.example` files are tracked. If you fork this repo to keep your own changes, check `git status` before every commit. A leaked token or password should be rotated, not just deleted from history.
- **Docker bypasses ufw.** A port published by a container (`ports: "8080:80"`) is opened by Docker's own iptables rules, ahead of ufw. Publish only what you mean to; bind databases to `127.0.0.1:5432:5432` or, better, publish nothing and use the `web` network. In tunnel mode Caddy publishes no ports at all.
- **Secrets passed as container environment** (the Cloudflare tunnel token) are visible to anyone in the `docker` group via `docker inspect` - another reason to keep that group small. The Dozzle password is stored only as a bcrypt hash.
- **Dozzle** reads the Docker socket. The `:ro` mount stops file writes but not API calls, so keep Dozzle's "actions" off (the default) and keep its password strong. It is only reachable through Caddy's basic auth.
- **Updates.** Unattended-upgrades installs *security* updates only and **does not reboot**. After kernel updates `/var/run/reboot-required` exists; reboot when convenient. Container images are not updated automatically - `docker compose pull` them.
- **fail2ban** bans an address for 1 hour after 5 failed SSH logins in 10 minutes. Key-only SSH makes password guessing pointless anyway.
- The installer's public-address check contacts `api.ipify.org`; set `VSK_SKIP_IP_CHECK=1` to skip it.
- Back up the Docker volumes `caddy_data` (certificates) and your apps' data; this kit does not.

## What gets changed on the server

`bootstrap.sh` (driven by `config.env`, idempotent, `--dry-run` aware): packages (`ufw fail2ban unattended-upgrades openssh-server sudo jq curl gnupg tzdata`), time zone, the admin user and its keys, optional swap file, ufw rules, `/etc/fail2ban/jail.d/10-vsk.local`, `/etc/apt/apt.conf.d/20auto-upgrades`, `/etc/docker/daemon.json` (merged with what is there; the original is kept as `.bak`), Docker CE + Compose plugin from `download.docker.com`, the `web` network, and finally `/etc/ssh/sshd_config.d/00-hardening.conf` (`PermitRootLogin no`, `PasswordAuthentication no`, ...). SSH is done last so an earlier failure never changes it. If you set `SSH_PORT` to something other than 22, the new port is opened in ufw first, port 22 stays open until you delete it, and on Ubuntu 24.04 the socket-activated `ssh.socket` is replaced by the plain service so the `Port` setting works.

## Layout

```
install.sh              one-command installer (clones to /opt/vps-starter-kit, runs bootstrap)
bootstrap.sh            server hardening + Docker; reads config.env
config.env.example      ADMIN_USER, TIMEZONE, SWAP_SIZE, SSH_PORT (+ optional MODE, SSH_KEY_FILE, SUDO_NOPASSWD)
scripts/                add-user, add-service-user, remove-user, dozzle-password
caddy/                  Caddy compose + Caddyfile + .env.example (+ tunnel / http-ip overrides, sites/)
dozzle/                 Dozzle compose
apps/example-app/       template app (traefik/whoami)
cloudflared/            Cloudflare Tunnel compose
tests/                  smoke.sh (bootstrap), install-tests.sh, scripts.sh, static.sh
```

## Testing

```bash
bash tests/static.sh                         # compose config + caddy validate (needs docker)
bash tests/smoke.sh --image ubuntu:24.04     # bootstrap in a systemd container, run twice
bash tests/smoke.sh --image debian:12 --platform linux/arm64   # arm64 via QEMU (only dry-run passes; ufw needs real netfilter)
bash tests/scripts.sh                        # user scripts + password helper
bash tests/install-tests.sh ubuntu24         # also: unsupported | ubuntu22-pty | debian-public
```

CI (`.github/workflows/ci.yml`) runs ShellCheck, the static checks, and the smoke test on Ubuntu 22.04, Ubuntu 24.04 and Debian 12.

### What can't be tested in containers

Tests run in privileged systemd containers on someone's PC or a CI runner, which share the host kernel. They do **not** prove:

- **Real HTTPS from Let's Encrypt** - needs public DNS and reachable ports. Local mode uses Caddy's internal CA instead, and public-mode config is checked but not exercised.
- **Provider firewalls and real networks** - security groups, VCN rules, Oracle's in-VM iptables, router port forwarding, CGNAT. The address-mismatch warning is tested only with a container's private address.
- **Cloudflare Tunnel** with a real token and hostnames (tests use a dummy token and talk to Caddy directly).
- **Swap** (skipped inside containers), **reboots** (that ufw, fail2ban, swap, time zone and Docker come back), and **kernel-dependent behaviour** of ufw/fail2ban bans on a real network path.
- **Unattended-upgrades actually installing** an update, and the real provider images (cloud-init, forced-command `authorized_keys`, custom sshd/iptables setups) - only generic distro images are used.
- **arm64 on real hardware** and **Raspberry Pi OS**. Under QEMU emulation only architecture detection and `--dry-run` could be exercised: `ufw` cannot run without real netfilter ("Couldn't determine iptables version"), so a full arm64 `bootstrap.sh` run is **untested**. Raspberry Pi OS 64-bit: should work, lightly tested at best.

Treat the first run on a new provider as a test: keep the first SSH session open until you have logged in from a second one.

## License

MIT - see [LICENSE](LICENSE).
