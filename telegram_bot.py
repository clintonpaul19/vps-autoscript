#!/usr/bin/env python3
"""Admin-only Telegram bot for vps-autoscript.

Original code, standard library only. It long-polls the Telegram Bot API
and turns a small set of commands into manage.py subcommand calls, so the
bot has no account logic of its own and can never disagree with the menu
about what an account is.

Configuration comes from /etc/vps-autoscript/telegram.env (written 0600 by
`menu setup-telegram`) or the environment, which wins:

    TELEGRAM_TOKEN=<bot token from @BotFather>
    TELEGRAM_ADMINS=<comma separated numeric Telegram user ids>

Only those ids are answered at all; everyone else is ignored in silence,
so the bot does not confirm to a stranger that it exists. There is no
token in this file and the token is scrubbed out of every log line.
"""
import json
import os
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.request

ENV_PATH = os.environ.get("VPS_AUTOSCRIPT_TELEGRAM_ENV",
                          "/etc/vps-autoscript/telegram.env")
API_ROOT = os.environ.get("TELEGRAM_API_ROOT", "https://api.telegram.org")
MESSAGE_LIMIT = 4000          # Telegram's cap is 4096 characters
MAX_CHUNKS = 5                # a full account list, not a denial of service
POLL_TIMEOUT = 50             # long-poll seconds, held open by Telegram

HELP = """vps-autoscript bot (admins only)

/status                          service status
/list [full]                     accounts; "full" includes client links
/online                          who is connected now
/addssh <name> <days> [sessions]
/addxray <vmess|vless|trojan|shadowsocks> <name> <days> [quota GB] [IP limit]
/trial <ssh|vmess|vless|trojan|shadowsocks> [days]
/delete <kind> <name>
/checklogin [kind]               who is logged in, one protocol or all
/expired                         expired and expiring accounts
/ports                           port table
/backup                          dated backup on the server (path only;
                                 the file holds secrets and is never sent)
/help

Quotas and limits of 0 mean unlimited. Everything else (renewals, limits,
backups, domain changes, uninstall) stays in the menu on the server, where
a mistake is harder to make from a phone keyboard."""

USAGE = {
    "addssh": "/addssh <name> <days> [session limit]",
    "addxray": "/addxray <vmess|vless|trojan|shadowsocks> <name> <days> "
               "[quota GB] [IP limit]",
    "trial": "/trial <ssh|vmess|vless|trojan|shadowsocks> [days]",
    "delete": "/delete <ssh|vmess|vless|trojan|shadowsocks> <name>",
}
KINDS = ("ssh", "vmess", "vless", "trojan", "shadowsocks", "ss")


# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

def load_env_file(path=ENV_PATH):
    values = {}
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                values[key.strip()] = value.strip().strip('"').strip("'")
    except OSError:
        pass
    return values


def parse_admins(raw):
    admins = set()
    for part in str(raw or "").replace(";", ",").split(","):
        part = part.strip()
        if part.isdigit():
            admins.add(int(part))
    return admins


def load_config(env=None, path=ENV_PATH):
    env = os.environ if env is None else env
    merged = {**load_env_file(path), **{k: v for k, v in env.items() if v}}
    token = (merged.get("TELEGRAM_TOKEN") or "").strip()
    admins = parse_admins(merged.get("TELEGRAM_ADMINS"))
    if not token:
        raise SystemExit(f"no TELEGRAM_TOKEN in {path} or the environment; "
                         f"run: menu setup-telegram")
    if not admins:
        raise SystemExit("no TELEGRAM_ADMINS configured; a bot with no admin "
                         "list would answer anybody, so it refuses to start")
    return token, admins


def manage_path():
    """manage.py beside this file first, then the installed location."""
    candidates = [os.environ.get("VPS_AUTOSCRIPT_MANAGE"),
                  os.path.join(os.path.dirname(os.path.abspath(__file__)),
                               "manage.py"),
                  "/usr/local/lib/vps-autoscript/manage.py"]
    for candidate in candidates:
        if candidate and os.path.isfile(candidate):
            return candidate
    return "/usr/local/lib/vps-autoscript/manage.py"


def is_admin(user_id, admins):
    try:
        return int(user_id) in admins
    except (TypeError, ValueError):
        return False


# --------------------------------------------------------------------------
# Command parsing: Telegram text in, manage.py argv out
# --------------------------------------------------------------------------

def parse_command(text):
    """('/addxray@vpsbot vless alice 30') -> ('addxray', ['vless', ...]).

    Returns (None, []) for anything that is not a command, so ordinary
    chatter in a group is never treated as an instruction.
    """
    text = (text or "").strip()
    if not text.startswith("/"):
        return None, []
    try:
        parts = shlex.split(text)
    except ValueError:      # unbalanced quotes; fall back to plain words
        parts = text.split()
    if not parts:
        return None, []
    command = parts[0][1:].split("@", 1)[0].lower()
    return (command or None), parts[1:]


def _number(value, label, integer=True):
    try:
        number = int(value) if integer else float(value)
    except ValueError:
        raise ValueError(f"{label} must be a number, not {value!r}")
    if number < 0:
        raise ValueError(f"{label} must not be negative")
    return number


def _kind(value, allow_ssh=True):
    kind = value.lower()
    if kind not in KINDS or (kind == "ssh" and not allow_ssh):
        allowed = "vmess, vless, trojan or shadowsocks" if not allow_ssh \
            else "ssh, vmess, vless, trojan or shadowsocks"
        raise ValueError(f"kind must be {allowed}, not {value!r}")
    return "shadowsocks" if kind == "ss" else kind


def manage_argv(command, args):
    """Translate one bot command to manage.py arguments.

    Returns None for commands answered here (/help), raises ValueError
    with a message fit to send back for anything malformed. Arguments are
    checked here and passed as a list, never through a shell, so a name
    full of semicolons is just an invalid name.
    """
    if command in ("help", "start"):
        return None
    if command == "status":
        return ["status"]
    if command in ("online", "checklogin"):
        return ["online", _kind(args[0])] if args else ["online"]
    if command == "expired":
        return ["expired"]
    if command == "ports":
        return ["ports"]
    if command == "backup":
        return ["backup", "--auto"]
    if command == "list":
        if args and args[0].lower() not in ("full", "brief"):
            raise ValueError("/list takes nothing, or 'full' for client links")
        return ["list"] if args and args[0].lower() == "full" \
            else ["list", "--brief"]
    if command == "addssh":
        if len(args) not in (2, 3):
            raise ValueError("usage: " + USAGE["addssh"])
        argv = ["add-ssh", args[0], str(_number(args[1], "days"))]
        if len(args) == 3:
            argv += ["--ip-limit", str(_number(args[2], "session limit"))]
        return argv
    if command == "addxray":
        if len(args) not in (3, 4, 5):
            raise ValueError("usage: " + USAGE["addxray"])
        argv = ["add-xray", _kind(args[0], allow_ssh=False), args[1],
                str(_number(args[2], "days"))]
        if len(args) >= 4:
            argv += ["--quota-gb",
                     str(_number(args[3], "quota GB", integer=False))]
        if len(args) == 5:
            argv += ["--ip-limit", str(_number(args[4], "IP limit"))]
        return argv
    if command == "trial":
        if len(args) not in (1, 2):
            raise ValueError("usage: " + USAGE["trial"])
        argv = ["trial", _kind(args[0])]
        if len(args) == 2:
            argv.append(str(_number(args[1], "days")))
        return argv
    if command == "delete":
        if len(args) != 2:
            raise ValueError("usage: " + USAGE["delete"])
        return ["delete", _kind(args[0]), args[1]]
    raise ValueError(f"unknown command /{command}\n\n{HELP}")


def run_manage(argv, timeout=120):
    try:
        result = subprocess.run([sys.executable, manage_path(), *argv],
                                capture_output=True, text=True,
                                timeout=timeout)
    except subprocess.TimeoutExpired:
        return f"manage.py {' '.join(argv)} timed out after {timeout}s"
    except OSError as exc:
        return f"could not run manage.py: {exc}"
    output = (result.stdout + result.stderr).strip()
    if result.returncode != 0 and not output:
        output = f"manage.py {' '.join(argv)} failed ({result.returncode})"
    return output or "(no output)"


def truncate_text(text, limit=MESSAGE_LIMIT * MAX_CHUNKS):
    text = text or ""
    if len(text) <= limit:
        return text
    note = "\n\n[truncated; run the menu on the server for the rest]"
    return text[:limit - len(note)].rstrip() + note


def chunk_text(text, limit=MESSAGE_LIMIT):
    """Split on line boundaries where possible; links are long single
    lines, so a hard split is still needed as the fallback."""
    text = truncate_text(text)
    chunks = []
    while len(text) > limit:
        cut = text.rfind("\n", 0, limit)
        if cut < limit // 2:
            cut = limit
        chunks.append(text[:cut].rstrip("\n"))
        text = text[cut:].lstrip("\n")
    if text:
        chunks.append(text)
    return chunks or ["(no output)"]


def handle_command(command, args, runner=run_manage):
    try:
        argv = manage_argv(command, args)
    except ValueError as exc:
        return str(exc)
    return HELP if argv is None else truncate_text(runner(argv))


# --------------------------------------------------------------------------
# Telegram Bot API
# --------------------------------------------------------------------------

class Telegram:
    def __init__(self, token, opener=urllib.request.urlopen):
        self._token = token
        self._opener = opener

    def _scrub(self, text):
        return str(text).replace(self._token, "<token>")

    def call(self, method, payload=None, timeout=30):
        request = urllib.request.Request(
            f"{API_ROOT}/bot{self._token}/{method}",
            data=json.dumps(payload or {}).encode(),
            headers={"Content-Type": "application/json"},
            method="POST")
        with self._opener(request, timeout=timeout) as response:
            body = json.loads(response.read().decode("utf-8", "replace"))
        if not body.get("ok"):
            raise RuntimeError(self._scrub(
                f"Telegram {method} failed: {body.get('description', body)}"))
        return body.get("result")

    def send(self, chat_id, text):
        for chunk in chunk_text(text):
            self.call("sendMessage",
                      {"chat_id": chat_id, "text": chunk,
                       "disable_web_page_preview": True})

    def poll(self, admins, runner=run_manage):
        """Long-poll forever. Network trouble backs off and retries; a bad
        token is the one thing worth dying over, because retrying it for
        a week helps nobody and systemd should show the failure."""
        offset, delay = None, 1
        while True:
            try:
                payload = {"timeout": POLL_TIMEOUT,
                           "allowed_updates": ["message"]}
                if offset is not None:
                    payload["offset"] = offset
                updates = self.call("getUpdates", payload,
                                    timeout=POLL_TIMEOUT + 15) or []
                delay = 1
            except urllib.error.HTTPError as exc:
                if exc.code in (401, 403, 404):
                    raise SystemExit(
                        f"Telegram rejected the bot token (HTTP {exc.code}); "
                        f"run menu setup-telegram again")
                print(f"Telegram HTTP {exc.code}, retrying in {delay}s",
                      file=sys.stderr, flush=True)
                time.sleep(delay)
                delay = min(delay * 2, 60)
                continue
            except (urllib.error.URLError, OSError, ValueError,
                    RuntimeError) as exc:
                print(f"poll failed ({self._scrub(exc)}), retrying in "
                      f"{delay}s", file=sys.stderr, flush=True)
                time.sleep(delay)
                delay = min(delay * 2, 60)
                continue
            for update in updates:
                offset = update.get("update_id", offset or 0) + 1
                message = update.get("message") or {}
                sender = (message.get("from") or {}).get("id")
                chat_id = (message.get("chat") or {}).get("id")
                command, args = parse_command(message.get("text"))
                if command is None or chat_id is None:
                    continue
                if not is_admin(sender, admins):
                    continue  # silence: no hint that the bot does anything
                try:
                    self.send(chat_id, handle_command(command, args, runner))
                except Exception as exc:  # one bad reply must not end the bot
                    print(f"reply failed: {self._scrub(exc)}",
                          file=sys.stderr, flush=True)


def main():
    token, admins = load_config()
    bot = Telegram(token)
    try:
        me = bot.call("getMe")
        print(f"vps-autoscript bot @{(me or {}).get('username', '?')} "
              f"listening for {len(admins)} admin(s)", flush=True)
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403, 404):
            raise SystemExit(f"Telegram rejected the bot token "
                             f"(HTTP {exc.code}); run menu setup-telegram")
        print(f"getMe failed (HTTP {exc.code}); polling anyway",
              file=sys.stderr, flush=True)
    except (urllib.error.URLError, OSError, ValueError, RuntimeError) as exc:
        print(f"getMe failed ({bot._scrub(exc)}); polling anyway",
              file=sys.stderr, flush=True)
    bot.poll(admins)


if __name__ == "__main__":
    main()
