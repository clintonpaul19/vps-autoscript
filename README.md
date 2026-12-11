# vps-autoscript

A full, readable VPS tunnel autoscript for **Ubuntu 22.04**, written from
scratch. No script password, no licence or IP check, no phone-home, no
compiled blobs or mystery zips. Ubuntu packages plus the official XTLS Xray
installer; every line is in this repo to read first.

Fail-fast throughout: one OS check (`VERSION_ID`, so 22.04.5 matches),
non-interactive apt with correct package names, forced IPv4, DNS checked
before TLS, ECDSA P-384 certificates, every download and config verified,
and a final service/port verification that must pass before "complete"
prints. It will not print success over a dead stack.

> **Testing note (11 Dec 2026):** tested for real on a fresh Ubuntu
> 22.04.5 VPS (1 GB RAM), installed from this GitHub repo. Three bugs the
> fresh box exposed were fixed in this repo: `xray version | head` dying
> under `pipefail` (SIGPIPE), root-run `xray -test` creating the access
> log root-owned so the xray service user could not open it, and
> ports/udp-status misreporting udpgw (TCP) and SlowDNS (off, not
> systemd-resolved). Proven end-to-end: full install verification (all
> services, timers and advertised ports, 0 failed units), Let's Encrypt
> P-384 TLS externally valid, real client traffic (HTTP 200) through
> VLESS/VMess/Trojan/Shadowsocks WS-TLS, Shadowsocks direct 8388 and
> VLESS gRPC 2053, SSH-WS 101 + SSH banner, SSH and Dropbear password
> tunnels, udpgw DNS through the SSH tunnel, stunnel, authenticated
> Dante SOCKS5 (wrong password rejected), OpenVPN UDP client auth and
> tunnel setup (same-box, route-nopull), quota accounting plus
> over-quota disable/unlock, trial/renew/delete, autobackup, speedtest,
> UFW + NAT + BBR, idempotent rerun, and reboot survival. Honest limits:
> the final code was not re-run as one uninterrupted install on a
> second fresh box (fixes were applied across reruns, so cert/state were
> reused after the first runs); unproven live: SlowDNS NS delegation,
> Telegram bot, Cloudflare DNS, rclone remote, OpenVPN internet traffic
> from a separate client / OpenVPN-WS client, IP-limit kick, tc speed
> limit, cert renewal, and phone-app clients.

## Install

Fresh Ubuntu 22.04 VPS, root, domain A record already pointing at the
server IPv4:

```bash
apt-get update -y && apt-get install -y wget && wget -O install.sh https://raw.githubusercontent.com/clintonpaul19/vps-autoscript/main/install.sh && chmod +x install.sh && ./install.sh
```

Nothing to edit before pasting: the installer asks for the domain,
validates it, and if DNS is not pointing at the server yet lets you
retry, enter a different domain, skip the check, or quit. Automation
can still pass `--domain NAME`, plus optional `--email` and
`--skip-dns-check`. Components are fetched from this repo and
sha256-verified against hashes pinned in `install.sh`.
Then run `menu`.

## Services and ports

| Service | Ports |
|---|---|
| HAProxy TLS front | 443, 8443, 2096, 2087 — paths `/vmess` `/vless` `/trojan` `/ss` `/ssh-ws` `/ovpn-ws` |
| HAProxy HTTP / non-TLS WS | 80, 8080, 8880 — same paths, ACME, client downloads |
| Xray gRPC TLS (nginx) | 2053 — `vmess-grpc`, `vless-grpc`, `trojan-grpc` |
| Shadowsocks direct | 8388 TCP/UDP, aes-256-gcm, multi-user |
| OpenSSH | 22, 2222, 2223 (root login left as found) |
| Dropbear | 109, 143 |
| SSH over SSL (stunnel) | 445, 777 |
| SOCKS5 (Dante, tunnel users only) | 1080 |
| OpenVPN | TCP/UDP 1194, local PKI, PAM, WS at `/ovpn-ws`, .ovpn downloads under a random token path |
| UDP gateway (udpgw protocol) | 127.0.0.1:7100, 7200, 7300 |
| SlowDNS (iodine, optional) | 53/UDP after `menu slowdns setup` — needs a delegated NS subdomain |
| Xray API / backends | loopback only |

Also: vnstat, fail2ban, chrony, haveged, sysstat, rclone, BBR+fq when the
kernel offers it, swap on small VPS, UFW (22 allowed first), logrotate,
minutely limit enforcement, daily expiry prune and autobackup, optional
daily reboot, Telegram bot unit (off until you set it up).

Note: HAProxy in HTTP mode rejects bare `Upgrade: websocket` requests
without a `Sec-WebSocket-Key` (400). Xray and apps in real WebSocket mode
send a key and work; keyless payload apps will not work through HAProxy.

## Feature checklist

Every feature the old script listed, mapped to this repo:

- [x] HAProxy multiport, nginx, SSL/P-384 + renewal, fix cert — `install.sh`, `menu fix-cert`
- [x] Xray VMess / VLESS / Trojan / Shadowsocks, WS TLS + non-TLS, gRPC, SS direct — `manage.py` render
- [x] Add / delete / renew / trial SSH and every Xray protocol — `menu add-ssh/add-xray/delete/renew/trial`
- [x] Check login per protocol, online users — `menu check-login [kind]`
- [x] Quota + limit-IP, check limit, autokill — `menu enforce` (minutely, Xray stats API + access-log fallback, SSH session limits), `check-limit`, `set-limits`, `autokill`
- [x] Kick users, lock/unlock accounts — `menu kick/lock/unlock`
- [x] Expired check (xp), delete expired — `menu xp/prune` + daily timer
- [x] Member list, links/configs — `menu list/show`
- [x] SSH password accounts, SSHD multiport, Dropbear, SSH-WS, SSH-SSL — `install.sh`
- [x] UDP mini 7100/7200/7300, UDP custom equivalent — original udpgw-protocol gateway (Ubuntu has no badvpn package), SS/OpenVPN UDP, `menu udp-status`
- [x] OpenVPN TCP/UDP + WS + client downloads — local easy-rsa PKI, no dead zip
- [x] SOCKS service — Dante 1080, PAM, tunnel group only
- [x] SlowDNS — iodine optional setup (not dnstt; needs NS delegation, off by default)
- [x] Telegram bot panel, bot notifications, bot backup, restart/stop bot — `telegram_bot.py` under systemd (not pm2), `menu setup-telegram/bot/bot-notification`; your own token, admin-only
- [x] Change domain / addhost, Cloudflare DNS helper — `menu change-domain/cloudflare-dns` (your token, never stored)
- [x] Backup / restore / autobackup / rclone — `menu backup/restore/autobackup/rclone-backup`, daily timer, rotation
- [x] Autoreboot — `menu autoreboot` (timer, off by default)
- [x] Bandwidth, speedtest, system info, ports — `menu bandwidth/speedtest/system-info/ports`
- [x] Clear cache, clear logs / logclean — `menu clear-cache/clear-logs` + logrotate
- [x] Limit speed — `menu limit-speed` (tc HTB, whole interface; replaces wondershaper)
- [x] Restart services, update script, uninstall — `menu restart/update/uninstall --yes`
- [x] vnstat, fail2ban, BBR, swap, banner, cron/timers, netfilter persistence (UFW + NAT units)

Named equivalents, not copies: NoobzVPN is a proprietary zip — the UDP
gateway + SS/OpenVPN UDP cover UDP tunnelling. pm2 is replaced by systemd.
Squid HTTP proxy is not shipped; authenticated SOCKS5 is. Opaque old
helpers are covered by the menu, `system-info` and `ports`.

## Accounts and limits

`menu` opens a dashboard — domain/IP/location, OS and kernel, CPU, RAM
and disk bars, uptime, vnStat traffic today and this month, certificate
days left, live service lights and account counts — over boxed,
colourised submenus for SSH, VMess, VLESS, Trojan, Shadowsocks,
OpenVPN/UDP, accounts, system tools, backup and Telegram. Account
creation prints a screenshot-ready card with every port, path, link,
quota and expiry; links are left unwrapped so they copy cleanly. SSH and
OpenVPN account creation asks for the username and password you choose —
it never silently invents a password (only the clearly labelled trial
accounts are automatic). Trojan and Shadowsocks also ask, with blank
clearly meaning "generate a random one"; VMess/VLESS use generated
UUIDs. The OpenVPN card shows a working unguessable download page plus
direct UDP and TCP `.ovpn` URLs, regenerated whenever an account is
created. A green service dot means functional, not just systemd-active:
every required unit is active and every key TCP/UDP port for that
service is listening (fail2ban's control socket and vnStat's database
stand in for ports they do not have); amber is partial and red is down. It fits
80 columns down to phone SSH widths, honours `NO_COLOR`, and caches slow
lookups (city/ISP refreshes in the background at most weekly;
`VPS_AUTOSCRIPT_NO_GEO=1` switches it off). Everything is also a
subcommand,
e.g. `menu add-xray vless alice 30 --quota-gb 100 --ip-limit 2`,
`menu add-ssh bob 30`, `menu trial vmess`, `menu check-limit`.
Quota is cumulative across Xray restarts (delta accounting); over-quota,
over-IP-limit or expired accounts are disabled with a reason and can be
unlocked/renewed. Tunnel users have `/bin/false`. Seeded 30-day `admin`
Xray accounts should be deleted or replaced.

## Licence

No licence file yet — the repo owner has not chosen one.
