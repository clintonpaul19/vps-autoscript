# vps-autoscript

A full, readable VPS tunnel autoscript for **Ubuntu 22.04, x86_64**, written
from scratch. No script password, no licence or IP check, no phone-home, no
mystery blobs or zips. Ubuntu packages, the official XTLS Xray installer, the
official Hysteria2 release binary pinned by version and sha256, and DNSTT
built on the box from its pinned upstream commit; every line of this project
is in this repo to read first. Other architectures are refused before
anything is changed, because that Hysteria2 hash is for amd64 only — an
existing install on another architecture is left running as found, rather
than half-upgraded or given an unverified binary.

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
> limit, cert renewal, and phone-app clients. A later live test
> the same day covered Hysteria2 (UDP 443, UDP 53 through the
> multiplexer, a hopping port and multi-port hopping, arbitrary SNI with
> Allow Insecure, real SOCKS traffic), DNSTT direct to UDP 53 carrying
> SSH simultaneously with Hysteria2, wrong-password rejection, reboot
> survival, and any-payload SSH (pipelined triple payload, custom
> methods/paths/Hosts, plain and TLS ports, real SSH auth; Xray, ACME
> and download regressions). Still unproven: recursive-resolver DNSTT
> (needs the owner's NS records), external UDP from a phone, and the
> actual phone injector apps.

## Install

Fresh Ubuntu 22.04 x86_64 VPS, root, domain A record already pointing at the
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
| HAProxy TLS front | 443, 8443, 2096, 2087 (TCP mode) — reserved paths `/vmess` `/vless` `/trojan` `/ss` `/ssh-ws` `/ovpn-ws`, **any other payload to SSH** |
| HAProxy HTTP / non-TLS WS | 80, 8080, 8880 — same, plus ACME and client downloads |
| SSH payload proxy | 127.0.0.1:10016 behind HAProxy — any injector payload, one 101, raw SSH to Dropbear 143 |
| Xray gRPC TLS (nginx) | 2053 — `vmess-grpc`, `vless-grpc`, `trojan-grpc` |
| Shadowsocks direct | 8388 TCP/UDP, aes-256-gcm, multi-user |
| OpenSSH | 22, 2222, 2223 (root login left as found) |
| Dropbear | 109, 143 (no root login; upstream for payload, SSH-WS, SSH-SSL and DNSTT) |
| SSH over SSL (stunnel) | 445, 777 |
| SOCKS5 (Dante, tunnel users only) | 1080 |
| OpenVPN | TCP/UDP 1194, local PKI, PAM, WS at `/ovpn-ws`, .ovpn downloads under a random token path |
| UDP gateway (udpgw protocol) | 127.0.0.1:7100, 7200, 7300 |
| Hysteria2 direct | 443/UDP (QUIC; TCP 443 stays HAProxy) |
| Hysteria2 port hopping | 20000–30000/UDP redirected to 443 (iptables NAT, reapplied on boot) |
| UDP 53 multiplexer | 53/UDP on the interface address — QUIC to Hysteria2, DNSTT-zone TXT to DNSTT, other DNS dropped |
| DNSTT (optional) | 127.0.0.1:10053 behind the multiplexer, upstream Dropbear 143 — after `menu dnstt setup` |
| Hysteria2 stats API | 127.0.0.1:10014, loopback only |
| SlowDNS (iodine) | retired — UDP 53 is the multiplexer; setup refuses while it exists |
| Xray API / backends | loopback only |

Also: vnstat, fail2ban, chrony, haveged, sysstat, rclone, BBR+fq when the
kernel offers it, swap on small VPS, UFW (22 allowed first), logrotate,
minutely limit enforcement, daily expiry prune and autobackup, optional
daily reboot, Telegram bot unit (off until you set it up).

## Any SSH payload

HAProxy runs in **TCP mode** and parses no HTTP. It waits for the first
line (so a request line split across packets still routes, and Xray pays
no added latency), recognises only the reserved paths above — with a path
boundary, so `/vless?ed=2048` is Xray and `/vlessXYZ` is a payload — plus
ACME and the tokenised download path (matched generically; the token is
never written into the 0644 HAProxy config), and sends **everything else**
to `ssh_payload_proxy.py`. That absorbs whatever the app sent and answers
exactly one `101 Switching Protocols` (with a correct
`Sec-WebSocket-Accept` if a key was present), then bridges raw SSH to Dropbear.
So on 443/8443/2096/2087 (TLS, any SNI) and 80/8080/8880 (plain), all of
these work with an ordinary SSH account:

- any method, invented ones included (`GET`, `POST`, `HEAD`, `OPTIONS`,
  `CONNECT`, `X`, …), any path, any or missing `Host`, HTTP/1.0 or 1.1;
- with or without `Upgrade` / `Connection` / `Sec-WebSocket-Key`, extra
  headers, a fake WebSocket upgrade that then speaks raw SSH;
- one header block or several pipelined back to back with different hosts
  in each — DarkTunnel, HTTP Injector, HTTP Custom and Napsternet style,
  e.g. `GET / HTTP/1.1[crlf]Host: a.example[crlf][crlf]X / HTTP/1.1[crlf]Host: [host][crlf][crlf]GET /anything HTTP/1.1[crlf]Host: b.example[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]`,
  and blocks that only arrive after the 101 are dropped before Dropbear;
- no payload at all: a bare SSH banner, or silence while waiting for the
  server banner (that one waits out HAProxy's 5-second inspect delay).

Honest limits: the six reserved first paths, ACME and `/clients-…/` keep
their meanings, so a payload *starting* on `/vless` goes to Xray, not SSH
(`/ssh-ws` is real RFC 6455 framing when a key is sent, and absorbs extra
pipelined blocks when it is not). A payload is answered once, so an app
mode that insists on a separate reply per split block before it will start
SSH may still stall. The opening payload is bounded (64 KiB, 5 s), the
upstream is fixed at loopback Dropbear — never an open proxy — and, as with
SSH-WS, Dropbear sees these logins from loopback. Unknown HTTP no longer gets
a web page on these ports: it gets a 101 and an SSH banner. HAProxy also
no longer adds `X-Real-IP`, so nginx's log shows loopback for ACME and
downloads; HAProxy's TCP log has the real client.

## Hysteria2, UDP 53 and DNSTT

One Hysteria2 daemon, three routes to it, all up at the same time — plus a
real DNS tunnel sharing the DNS port:

1. **UDP 443 direct.** QUIC; TCP 443 is still HAProxy, so nothing else moved.
2. **Port hopping, UDP 20000–30000.** One idempotent iptables NAT rule
   (`PREROUTING -p udp --dport 20000:30000 -j REDIRECT --to-ports 443`,
   reapplied on boot by the NAT unit) lands the whole range on the daemon,
   and UFW opens the range. Account links carry `443,20000-30000`; 53 is
   deliberately not in the hopping set, because 53 is the multiplexer, not
   a redirect. The range is reserved on every interface, tunnels included:
   an OpenVPN client sending UDP to an internet host on 20000–30000 is
   redirected here too.
3. **UDP 53, through `udp53_mux.py`.** A small original multiplexer binds
   the interface address on 53 (never the wildcard, so systemd-resolved
   keeps 127.0.0.53, and never a NATed public address the box cannot bind).
   Strictly validated TXT queries for the delegated DNSTT zone go to
   dnstt-server on 127.0.0.1:10053, every other DNS query is dropped — this
   is never an open resolver — and anything that is not DNS, which is what
   QUIC is, goes to Hysteria2 on 127.0.0.1:443.

Accounts: `menu add-hysteria NAME DAYS [--quota-gb N] [--ip-limit N]` (no
account is seeded). The card prints all three links. **Any SNI is accepted**
(`sniGuard: disable`, on the owner's instruction) and every link carries
`insecure=1` with no certificate pin, so **keep Allow Insecure ON** in the
client and the SNI can be changed to any value. The cost, plainly: clients
do not verify the server certificate, so a man in the middle could
impersonate this server. Certificate renewal needs no Hysteria2 restart —
it re-reads the files on each handshake — but account changes do restart it
(it has no hot reload), dropping live Hysteria2 connections briefly. Quota
comes from its loopback stats API; the limit counts **devices, not IPs**,
because traffic proxied in on 53 reaches Hysteria2 from loopback and the
real client IP is not visible to it.

**DNSTT** is installed but not switched on by the installer, and there is no
extra prompt: Hysteria2 on 53 works before any delegation exists. Create

```
A    tns.<domain>  ->  <this server IPv4>
NS   t.<domain>    ->  tns.<domain>
```

(no AAAA for either name, nothing else under `t.<domain>`), then run
`menu dnstt setup` (`--ns`/`--tns` for other names). It generates the
keypair once, points the multiplexer zone at it, starts dnstt-server with
Dropbear on 127.0.0.1:143 as the upstream, and prints the exact records and public
key. `menu dnstt status` / `menu dnstt disable` do what they say; disabling
clears the zone and leaves Hysteria2 on 53 untouched. A reinstall preserves
an existing multiplexer zone and keypair. Clients run dnstt-client against a
DNS resolver with that domain and public key, then SSH to the local port it
listens on, with an ordinary SSH account from this menu.

Upstream, pinned: **Hysteria2 v2.14.0** (MIT, HyNetworks), the plain
`hysteria-linux-amd64` release asset — not the AVX build — sha256-checked
before it is moved into place, and not re-downloaded when the installed
binary already matches. **DNSTT v1.20260501.0** (David Fifield, CC0 / public
domain), cloned by tag, verified against the pinned commit, and built here
(server and client, one CPU at a time so a 1 GB box survives it) only when
missing or the pin has moved; git and `golang-1.23` are installed for that
build and not otherwise. `net.core.rmem_max`/`wmem_max` are raised to 16 MiB
so QUIC socket buffers are not silently capped.

Honest caveats:

- UDP 53 Hysteria2 is QUIC on the DNS port, **not DNS tunnelling**. A carrier
  doing real DPI on 53 — checking that packets are DNS, or only allowing its
  own resolvers — can still block or throttle it. DNSTT is the route that is
  actually DNS.
- DNSTT needs the NS delegation above to exist and propagate, and a recursive
  resolver in the middle that will carry it; no installer can create those
  records. It is slow, as DNS tunnels are.
- Port hopping needs a client app that supports a port range in the link;
  the 53 and 443 links are there for apps that do not.
- The device limit is not an IP limit (above), and iodine SlowDNS cannot
  share 53 with the multiplexer: an older install's iodine is switched off
  during the upgrade, its env file kept, and `slowdns-setup.sh` refuses
  while the multiplexer unit exists.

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
- [x] SSH password accounts, SSHD multiport, Dropbear, SSH-WS, SSH-SSL, any-payload SSH injector proxy (any method/path/Host/blocks) — `install.sh`, `ssh_payload_proxy.py`
- [x] UDP mini 7100/7200/7300, UDP custom equivalent — original udpgw-protocol gateway (Ubuntu has no badvpn package), SS/OpenVPN UDP, `menu udp-status`
- [x] OpenVPN TCP/UDP + WS + client downloads — local easy-rsa PKI, no dead zip
- [x] SOCKS service — Dante 1080, PAM, tunnel group only
- [x] Hysteria2 — UDP 443 direct, 20000–30000 port hopping, UDP 53 via the multiplexer, any SNI + insecure links, quota + device limit — `menu add-hysteria`
- [x] DNSTT DNS tunnel to SSH, sharing UDP 53 with Hysteria2 — `menu dnstt setup/status/disable` (needs NS delegation, off until set up)
- [x] SlowDNS — iodine retired in favour of DNSTT above; legacy unit/script only switch an old install off cleanly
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
Hysteria2, OpenVPN/UDP (DNSTT lives there), accounts, system tools,
backup and Telegram. Account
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

No licence file yet — the repo owner has not chosen one. Upstream daemons
keep their own: Hysteria2 is MIT, DNSTT is CC0 / public domain, Xray and the
Ubuntu packages are under their respective licences.
