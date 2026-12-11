#!/usr/bin/env python3
"""Account manager for vps-autoscript.

Original code. State lives in one JSON file; the Xray config is rendered
from that state, tested with the xray binary when present, and only then
moved into place. Nothing here phones home.
"""
import argparse
import base64
import datetime
import json
import os
import pwd
import re
import secrets
import subprocess
import sys
import tempfile
import urllib.parse
import uuid

STATE_PATH = os.environ.get("VPS_AUTOSCRIPT_STATE", "/etc/vps-autoscript/state.json")
XRAY_CONFIG = os.environ.get("VPS_AUTOSCRIPT_XRAY_CONFIG", "/usr/local/etc/xray/config.json")
XRAY_BIN = os.environ.get("VPS_AUTOSCRIPT_XRAY_BIN", "/usr/local/bin/xray")

PROTOCOLS = {
    "vmess": {"port": 10001, "path": "/vmess"},
    "vless": {"port": 10002, "path": "/vless"},
    "trojan": {"port": 10003, "path": "/trojan"},
}
SERVICES = ["ssh", "dropbear", "nginx", "xray", "ssh-ws",
            "openvpn-server@server-tcp", "openvpn-server@server-udp",
            "vnstat", "fail2ban", "chrony"]
NAME_RE = re.compile(r"^[a-z_][a-z0-9_-]{1,30}$")


def die(msg):
    sys.exit(f"error: {msg}")


def load_state():
    try:
        with open(STATE_PATH, encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError:
        die(f"no state file at {STATE_PATH}; run install.sh first")


def save_state(state):
    directory = os.path.dirname(STATE_PATH)
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".state-", text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(state, fh, indent=2)
            fh.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, STATE_PATH)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def expiry_date(days):
    if days <= 0:
        die("days must be a positive number")
    return (datetime.date.today() + datetime.timedelta(days=days)).isoformat()


def is_expired(account):
    return datetime.date.fromisoformat(account["expiry"]) < datetime.date.today()


def xray_config(state):
    inbounds = []
    for proto, spec in PROTOCOLS.items():
        clients = []
        for acct in state.get("xray", []):
            if acct["protocol"] != proto or is_expired(acct):
                continue
            if proto == "trojan":
                clients.append({"password": acct["secret"], "email": acct["name"]})
            elif proto == "vmess":
                clients.append({"id": acct["secret"], "alterId": 0, "email": acct["name"]})
            else:
                clients.append({"id": acct["secret"], "email": acct["name"]})
        settings = {"clients": clients}
        if proto == "vless":
            settings["decryption"] = "none"
        inbounds.append({
            "tag": proto,
            "listen": "127.0.0.1",
            "port": spec["port"],
            "protocol": proto,
            "settings": settings,
            "streamSettings": {
                "network": "ws",
                "security": "none",
                "wsSettings": {"path": spec["path"]},
            },
            "sniffing": {"enabled": True, "destOverride": ["http", "tls"]},
        })
    return {
        "log": {"loglevel": "warning"},
        "inbounds": inbounds,
        "outbounds": [
            {"protocol": "freedom", "tag": "direct"},
            {"protocol": "blackhole", "tag": "blocked"},
        ],
        "routing": {"rules": [
            {"type": "field", "ip": ["geoip:private"], "outboundTag": "blocked"},
        ]},
    }


def render_xray(state, restart=True):
    config = xray_config(state)
    directory = os.path.dirname(XRAY_CONFIG)
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".config-", suffix=".json", text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(config, fh, indent=2)
            fh.write("\n")
        # Never swap in a config the binary itself rejects.
        if os.access(XRAY_BIN, os.X_OK):
            result = subprocess.run([XRAY_BIN, "run", "-test", "-config", tmp],
                                    capture_output=True, text=True)
            if result.returncode != 0:
                die("xray rejected the rendered config, keeping the old one:\n"
                    + (result.stdout + result.stderr).strip())
        os.chmod(tmp, 0o644)
        os.replace(tmp, XRAY_CONFIG)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    if restart:
        subprocess.run(["systemctl", "restart", "xray"], check=True)


def link_for(state, acct):
    domain = state["domain"]
    proto, name, secret = acct["protocol"], acct["name"], acct["secret"]
    path = PROTOCOLS[proto]["path"]
    if proto == "vmess":
        payload = {
            "v": "2", "ps": name, "add": domain, "port": "443", "id": secret,
            "aid": "0", "scy": "auto", "net": "ws", "type": "none",
            "host": domain, "path": path, "tls": "tls", "sni": domain,
        }
        return "vmess://" + base64.b64encode(
            json.dumps(payload).encode()).decode()
    query = {"security": "tls", "type": "ws", "host": domain,
             "path": path, "sni": domain}
    if proto == "vless":
        query = {"encryption": "none", **query}
    return (f"{proto}://{urllib.parse.quote(secret, safe='')}@{domain}:443?"
            f"{urllib.parse.urlencode(query)}#{urllib.parse.quote(name)}")


def show_xray(state, acct):
    print(f"{acct['protocol']}  {acct['name']}  expires {acct['expiry']}")
    print(f"  {link_for(state, acct)}")


def add_xray(state, proto, name, days):
    if proto not in PROTOCOLS:
        die(f"protocol must be one of: {', '.join(PROTOCOLS)}")
    if not NAME_RE.match(name):
        die("name must be lowercase letters, digits, - or _ (2-31 chars)")
    if any(a["protocol"] == proto and a["name"] == name for a in state["xray"]):
        die(f"{proto} account {name!r} already exists")
    acct = {
        "protocol": proto,
        "name": name,
        "secret": secrets.token_urlsafe(18) if proto == "trojan" else str(uuid.uuid4()),
        "expiry": expiry_date(days),
    }
    state["xray"].append(acct)
    save_state(state)
    render_xray(state)
    show_xray(state, acct)
    return acct


def add_ssh(state, name, days, password=None):
    if not NAME_RE.match(name):
        die("username must be lowercase letters, digits, - or _ (2-31 chars)")
    try:
        pwd.getpwnam(name)
        die(f"system user {name!r} already exists")
    except KeyError:
        pass
    expiry = expiry_date(days)
    password = password or secrets.token_urlsafe(12)
    subprocess.run(["useradd", "-M", "-N", "-s", "/bin/false",
                    "-e", expiry, "-G", "vps-tunnel", name], check=True)
    subprocess.run(["chpasswd"], input=f"{name}:{password}\n",
                   text=True, check=True)
    state["ssh"] = [a for a in state["ssh"] if a["name"] != name]
    state["ssh"].append({"name": name, "expiry": expiry})
    save_state(state)
    domain = state["domain"]
    print(f"ssh  {name}  expires {expiry}")
    print(f"  host {domain}  user {name}  password {password}")
    print("  OpenSSH 22/2222/2223, Dropbear 109/143, SSH-WS 443 path /ssh-ws,")
    print("  OpenVPN TCP/UDP 1194 (same username/password)")


def delete(state, kind, name):
    if kind == "ssh":
        if not any(a["name"] == name for a in state["ssh"]):
            die(f"no ssh account {name!r} in state (refusing to touch other system users)")
        subprocess.run(["userdel", name], check=False)
        state["ssh"] = [a for a in state["ssh"] if a["name"] != name]
        save_state(state)
    elif kind in PROTOCOLS:
        before = len(state["xray"])
        state["xray"] = [a for a in state["xray"]
                         if not (a["protocol"] == kind and a["name"] == name)]
        if len(state["xray"]) == before:
            die(f"no {kind} account {name!r}")
        save_state(state)
        render_xray(state)
    else:
        die("kind must be ssh, vmess, vless or trojan")
    print(f"deleted {kind} {name}")


def prune(state):
    changed = False
    kept = []
    for acct in state["xray"]:
        if is_expired(acct):
            print(f"expired, removing {acct['protocol']} {acct['name']}")
            changed = True
        else:
            kept.append(acct)
    state["xray"] = kept
    for acct in list(state["ssh"]):
        if is_expired(acct):
            print(f"expired, removing ssh {acct['name']}")
            subprocess.run(["userdel", acct["name"]], check=False)
            state["ssh"].remove(acct)
            changed = True
    if changed:
        save_state(state)
        render_xray(state)
    else:
        print("nothing expired")


def list_accounts(state):
    print(f"domain: {state['domain']}")
    if not state["ssh"] and not state["xray"]:
        print("no accounts yet")
    for acct in state["ssh"]:
        mark = " EXPIRED" if is_expired(acct) else ""
        print(f"ssh     {acct['name']}  expires {acct['expiry']}{mark}")
    for acct in state["xray"]:
        show_xray(state, acct)


def service_status():
    for svc in SERVICES:
        result = subprocess.run(["systemctl", "is-active", svc],
                                capture_output=True, text=True)
        print(f"{svc:28} {result.stdout.strip() or 'unknown'}")


def interactive(state):
    actions = [
        ("List accounts and links", lambda: list_accounts(state)),
        ("Add SSH/OpenVPN account", lambda: add_ssh(
            state, input("username: ").strip(), int(input("days: ")))),
        ("Add Xray account", lambda: add_xray(
            state, input("protocol (vmess/vless/trojan): ").strip(),
            input("name: ").strip(), int(input("days: ")))),
        ("Delete account", lambda: delete(
            state, input("kind (ssh/vmess/vless/trojan): ").strip(),
            input("name: ").strip())),
        ("Service status", service_status),
        ("Restart services", lambda: subprocess.run(
            ["systemctl", "restart", *SERVICES], check=True)),
        ("Remove expired accounts", lambda: prune(state)),
    ]
    while True:
        print("\nvps-autoscript")
        for i, (label, _) in enumerate(actions, 1):
            print(f" {i}) {label}")
        print(" 0) Exit")
        choice = input("choice: ").strip()
        if choice == "0":
            return
        if choice.isdigit() and 1 <= int(choice) <= len(actions):
            try:
                actions[int(choice) - 1][1]()
            except (ValueError, subprocess.CalledProcessError) as exc:
                print(f"error: {exc}")
        else:
            print("not a valid choice")


def main():
    parser = argparse.ArgumentParser(prog="menu", description=__doc__)
    sub = parser.add_subparsers(dest="command")
    p = sub.add_parser("add-ssh"); p.add_argument("name"); p.add_argument("days", type=int)
    p.add_argument("--password")
    p = sub.add_parser("add-xray"); p.add_argument("protocol"); p.add_argument("name")
    p.add_argument("days", type=int)
    p = sub.add_parser("delete"); p.add_argument("kind"); p.add_argument("name")
    sub.add_parser("list")
    sub.add_parser("status")
    sub.add_parser("restart")
    sub.add_parser("prune")
    p = sub.add_parser("render"); p.add_argument("--no-restart", action="store_true")
    p = sub.add_parser("init"); p.add_argument("domain")
    args = parser.parse_args()

    if os.geteuid() != 0:
        die("run as root")
    if args.command == "init":
        state = {"domain": args.domain, "ssh": [], "xray": []}
        # Seed one account per protocol: an inbound with no clients at all
        # is rejected by some Xray builds, and this gives the owner working
        # links on day one. Delete them with: menu delete <protocol> admin
        for proto in PROTOCOLS:
            state["xray"].append({
                "protocol": proto, "name": "admin",
                "secret": (secrets.token_urlsafe(18) if proto == "trojan"
                           else str(uuid.uuid4())),
                "expiry": expiry_date(30),
            })
        save_state(state)
        render_xray(state, restart=False)
        return
    state = load_state()
    if args.command is None:
        interactive(state)
    elif args.command == "add-ssh":
        add_ssh(state, args.name, args.days, args.password)
    elif args.command == "add-xray":
        add_xray(state, args.protocol, args.name, args.days)
    elif args.command == "delete":
        delete(state, args.kind, args.name)
    elif args.command == "list":
        list_accounts(state)
    elif args.command == "status":
        service_status()
    elif args.command == "restart":
        subprocess.run(["systemctl", "restart", *SERVICES], check=True)
    elif args.command == "prune":
        prune(state)
    elif args.command == "render":
        render_xray(state, restart=not args.no_restart)


if __name__ == "__main__":
    main()
