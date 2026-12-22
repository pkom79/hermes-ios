"""Durable APNs outbox. Hermes remains the only owner of conversation execution.

Uses documented plugin hooks and the read-only session store. No WebSocket attachment, polling of transcripts,
second agent, or changes to Hermes sources.

Alerts: an agent needs an approval or an answer, a reply the phone is waiting for ended, a routine reported, or
Hermes restarted during the work. Text is encrypted end to end (AES-256-GCM, one key per installation+connection,
held only in notifications.sqlite) and composed by the app's Notification Service Extension.
Privacy rule: neither a key nor clear text (agent, conversation, preview, command) is ever logged, returned by an
API or put in an error message.

Live Activity updates carry NO conversation text, because they cross Apple unencrypted.
"""
from __future__ import annotations

import asyncio
import base64
import binascii
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import json
import logging
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import threading
import time
import uuid

# HTTP/2 is mandatory for APNs. Images that lack `h2` can ship its pure-Python wheels (h2, hyperframe, hpack)
# next to the plugin in `_vendor/`; installed packages always win because the folder is appended, not prepended.
_VENDOR = Path(__file__).resolve().parent / "_vendor"
if _VENDOR.is_dir() and str(_VENDOR) not in sys.path:
    sys.path.append(str(_VENDOR))

log = logging.getLogger("hermes_ios_push")
TOPIC = "org.hermesios.HermesIOS"      # `topic` in apns.json replaces it for a build with its own bundle identifier
BRAND = "Hermes PK"
MAX_AGE = 24 * 60 * 60
KEY_BYTES = 32            # AES-256-GCM
MAX_PAYLOAD = 4096        # APNs limit for the whole JSON body
PREVIEW_CHARS = 140
COMMAND_CHARS, COMMAND_LINES = 400, 8      # a longer command is read in the app, never approved from an alert
PROMPT_GRACE = 20         # seconds before a phone that didn't start the work hears about a question
LATE_EXPECT = 15          # a reply can start before the phone's "I'm waiting for this" arrives
SENDER_FRESH = 30         # seconds without a heartbeat after which the sender counts as gone
AGENT_CHARS, CONVERSATION_CHARS = 60, 100
TOOL_PER_HOUR, TOOL_PER_DAY = 5, 20
TURN_MARKER_AGE = 6 * 60 * 60
CRON_DELIVERY_WINDOW = 60 * 60
PRESENCE_TTL = (5, 120)
LIVE_TTL = 8 * 60 * 60            # an activity registration expires after 8 h (Apple ends a Live Activity after 8 h)
LIVE_UPDATE_INTERVAL = 5          # at most one `update` per activity every 5 s (the last one wins)
LIVE_DISMISS_AFTER = 15 * 60      # `end` removes the activity from the Lock Screen 15 min later
LIVE_UPDATE_TTL, LIVE_END_TTL = 120, 60 * 60       # apns-expiration, seconds after sending
LIVE_RETRY_DELAY = 10
LIVE_TOPIC_SUFFIX = ".push-type.liveactivity"
LIVE_STALE_AFTER = 10 * 60        # the card stops counting when nothing confirmed the work for this long
# Phases and labels of a reply card. The app decides the icon from the phase.
LIVE_END = {"done": "Reply ready", "failed": "Couldn’t finish", "stopped": "Stopped", "restarted": "Hermes restarted"}
LIVE_WAITING = {"approval": "Waiting for your approval", "question": "Has a question", "answer": "Needs your answer"}
LIVE_WORKING = "Working"
LIVE_QUEUE_LIMIT = 256            # jobs waiting in memory for the hook worker thread
WIDGETS_DEFAULT_MINUTES, WIDGETS_MAX_MINUTES = 60, 7 * 24 * 60
# Conversations a phone can open. `local` is what Hermes 1.x records for the app, the desktop and the terminal.
PHONE_SOURCES = {"local", "cli", "desktop", "gui", "tui", "web"}
PROMPT_KINDS = {"approval": "approval", "clarify": "question"}      # anything else a person answers: `answer`
ROUTINE = re.compile(r'\[Cronjob "')

# What the phone shows when it can't decrypt the content. Nothing here names an agent or a chat.
GENERIC = {
    "turn": "An agent finished a reply.",
    "failed": "An agent couldn’t finish. Open the app to see why.",
    "approval": "An agent is waiting for your approval.",
    "question": "An agent has a question.",
    "answer": "An agent needs your answer.",
    "expired": "Time ran out for an approval, so nothing was approved.",
    "unanswered": "Time ran out for a question.",
    "restarted": "Hermes restarted before an agent finished. Open the app to check.",
    "tool": "New message from an agent.",
    "test": "Alerts from this server reach your iPhone.",
}
PASSIVE = {"expired", "unanswered"}      # replaces an alert already on screen: no sound


def data_home() -> Path:
    from hermes_constants import get_default_hermes_root
    return Path(os.environ.get("HERMES_IOS_PUSH_HOME") or get_default_hermes_root() / "ios-push")


# ---------------------------------------------------------------- crypto (CONTRACT §1-§2)

def decode_key(value) -> bytes:
    """Validate a base64 (standard alphabet) 32-byte key. Raises ValueError WITHOUT echoing the value."""
    if not isinstance(value, str) or not value or len(value) > 64:
        raise ValueError("invalid key")
    try:
        raw = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError):
        raise ValueError("invalid key") from None
    if len(raw) != KEY_BYTES:
        raise ValueError("invalid key")
    return raw


def encrypt_content(key: bytes, event_id: str, content: dict, nonce: bytes | None = None) -> str:
    """base64(nonce[12] || ciphertext || tag[16]); AAD = UTF-8 bytes of event_id; compact UTF-8 JSON."""
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    nonce = nonce or os.urandom(12)
    plain = json.dumps(content, ensure_ascii=False, separators=(",", ":")).encode()
    return base64.b64encode(nonce + AESGCM(key).encrypt(nonce, plain, event_id.encode())).decode()


def decrypt_content(key: bytes, event_id: str, enc: str) -> dict:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    raw = base64.b64decode(enc, validate=True)
    return json.loads(AESGCM(key).decrypt(raw[:12], raw[12:], event_id.encode()))


# ---------------------------------------------------------------- text helpers

def strip_markdown(text) -> str:
    t = str(text or "")
    t = re.sub(r"```[^\n]*\n?", " ", t)                          # fence markers (keep the code text)
    t = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", t)              # images -> alt
    t = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", t)               # links -> label
    t = re.sub(r"\[([^\]]+)\]\[[^\]]*\]", r"\1", t)              # reference links
    t = re.sub(r"<[^>\n]{1,200}>", " ", t)                       # html tags / autolinks
    t = re.sub(r"(?m)^\s{0,3}#{1,6}\s*", "", t)                  # headings
    t = re.sub(r"(?m)^\s*>+\s?", "", t)                          # quotes
    t = re.sub(r"(?m)^\s*([-*+]|\d+[.)])\s+", "", t)             # list markers
    t = re.sub(r"(?m)^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$", " ", t)   # table rules / hr
    t = t.replace("|", " ")
    t = re.sub(r"`+([^`]*)`+", r"\1", t)                         # inline code
    t = re.sub(r"(\*\*|__)(.+?)\1", r"\2", t, flags=re.S)         # bold
    t = re.sub(r"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?!\w)", r"\1", t, flags=re.S)   # italics
    t = re.sub(r"(?<!\w)_(?!\s)(.+?)(?<!\s)_(?!\w)", r"\1", t, flags=re.S)
    t = re.sub(r"~~(.+?)~~", r"\1", t, flags=re.S)
    return re.sub(r"\s+", " ", t).strip()


def truncate(text, limit: int) -> str:
    """Cut at a word boundary where possible, ending with an ellipsis; never longer than `limit`."""
    text = re.sub(r"\s+", " ", str(text or "")).strip()
    if len(text) <= limit:
        return text
    cut = text[:max(limit - 1, 0)]
    space = cut.rfind(" ")
    if space >= limit * 0.6:
        cut = cut[:space]
    return cut.rstrip(" ,;:.-–—") + "…"


def make_preview(text, limit: int = PREVIEW_CHARS) -> str:
    return truncate(strip_markdown(text), limit)


def agent_display_name(home, profile: str) -> str:
    """ui_meta.hermes-bots.title, else display_name, else the profile name (same order as the app).
    The main agent's profile is called "default"; the app shows it as Hermes."""
    name = ""
    try:
        from hermes_cli.profiles import read_profile_meta
        meta = read_profile_meta(Path(home))
        name = (meta.get("bot_title") or meta.get("display_name") or "").strip()
    except Exception:
        try:
            import yaml
            data = yaml.safe_load((Path(home) / "profile.yaml").read_text(encoding="utf-8")) or {}
            bots = (data.get("ui_meta") or {}).get("hermes-bots") or {}
            name = str(bots.get("title") or data.get("display_name") or "").strip()
        except Exception:
            name = ""
    return truncate(name or ("Hermes" if profile == "default" else profile), AGENT_CHARS)


# ---------------------------------------------------------------- payload

def thread_id(row) -> str:
    base = f'{row["connection"]}:{row["profile"]}'
    return hashlib.sha256((base + (f':{row["session"]}' if row["session"] else "")).encode()).hexdigest()


def collapse_id(prompt: str) -> str:
    """Same value for a question and for whatever replaces its alert (at most 64 bytes for Apple)."""
    return "p-" + hashlib.sha256(prompt.encode()).hexdigest()[:40]


def notification_payload(row):
    """APNs JSON for an outbox row. `enc` (when present) is already sealed for the target device."""
    enc, kind = row.get("enc"), row.get("kind") or "turn"
    hermes = {"version": 1, "connection_id": row["connection"], "profile": row["profile"]}
    if row["session"]:
        hermes["session_id"] = row["session"]
    hermes.update({"event_id": row["event"], "kind": kind})
    if row.get("prompt"):
        hermes["prompt_id"] = row["prompt"]
    if kind == "clear":      # silent: the app removes the alert of a question answered elsewhere
        return {"aps": {"content-available": 1}, "hermes": hermes}
    aps = {"alert": {"title": BRAND, "body": GENERIC.get(kind, GENERIC["tool"])}, "thread-id": thread_id(row)}
    if kind in PASSIVE:
        aps["interruption-level"] = "passive"
    else:
        aps["sound"] = "default"
    if enc:
        aps["mutable-content"] = 1
        hermes["enc"] = enc
    return {"aps": aps, "hermes": hermes}


def safe_command(command) -> str:
    """The exact command when a person can judge it from an alert, else "" (the app shows it in full)."""
    text = str(command or "").strip()
    if not text or len(text) > COMMAND_CHARS or text.count("\n") >= COMMAND_LINES:
        return ""
    # Invisible or direction-changing characters could make the text on screen differ from what runs.
    return text if all(c in "\n\t" or c.isprintable() for c in text) else ""


def content_for(kind: str, content: dict | None, previews: bool) -> dict | None:
    """What this device may read. Without previews: who it is, and the command an approval is about."""
    if not content or previews or kind == "tool":
        return content
    return {k: v for k, v in content.items() if k not in {"conversation", "preview"}}


def seal(key: bytes, row: dict, content: dict) -> str | None:
    """Encrypt `content` for a device so that the whole APNs body stays under MAX_PAYLOAD bytes. The preview is
    shortened to fit, a command never is. If that is impossible, return None (generic notification). Never raises."""
    try:
        base = {"agent": truncate(content.get("agent", ""), AGENT_CHARS),
                "conversation": truncate(content.get("conversation", ""), CONVERSATION_CHARS)}
        for name in ("command", "prompt", "deadline"):
            if content.get(name):
                base[name] = content[name]
        preview = str(content.get("preview", ""))
        while True:
            enc = encrypt_content(key, row["event"], {**base, "preview": preview})
            size = len(json.dumps(notification_payload({**row, "enc": enc}), ensure_ascii=False,
                                  separators=(",", ":")).encode())
            if size < MAX_PAYLOAD - 64:          # margin for serialisation differences
                return enc
            if not preview:
                return None
            preview = truncate(preview, int(len(preview) * 0.8)) if len(preview) > 20 else ""
    except Exception as error:
        log.warning("Notification content could not be sealed (%s)", type(error).__name__)
        return None


# ---------------------------------------------------------------- Live Activity payloads (CONTRACT-LIVE §3)

DEFAULT_TOOL_LABEL = "Using a tool"
# Only the NAME of a tool is looked at, never its arguments or result. First match wins.
_TOOL_LABELS = (
    (("agenda", "calendar", "calendrier"), "Checking a calendar"),
    (("gmail", "mail", "courriel"), "Checking email"),
    (("weather", "meteo"), "Checking the weather"),
    (("memory", "session_search"), "Checking its memory"),
    (("browser", "computer_use"), "Browsing the web"),
    (("terminal", "execute_code", "process_manage", "shell", "bash"), "Running a command"),
    (("web_", "x_search", "internet"), "Searching the web"),
    (("file", "patch"), "Working with files"),
)


def tool_label(tool_name) -> str:
    """Fixed label for a tool name. Nothing but the name is used: the result is one of this table."""
    name = str(tool_name or "").lower()[:200]
    for needles, label in _TOOL_LABELS:
        if any(n in name for n in needles):
            return label
    return DEFAULT_TOOL_LABEL


def _widgets_key(installation, connection) -> str:
    return f"widgets:{installation}:{connection}"


def _number(value):
    value = float(value)
    return int(value) if value.is_integer() else value


def live_state(phase: str, title: str, detail: str, started_at, now=None) -> dict:
    """The content-state sent to ActivityKit: EXACTLY phase, title, detail, muted, startedAt, updatedAt."""
    return {"phase": phase, "title": truncate(title, AGENT_CHARS), "detail": detail, "muted": False,
            "startedAt": _number(started_at), "updatedAt": int(now or time.time())}


def live_payload(row) -> dict:
    """APNs JSON of a Live Activity event. `row` carries event ("update"|"end"), state (JSON content-state) and
    timestamp (integer seconds, strictly increasing per activity)."""
    timestamp = int(row["timestamp"])
    aps = {"timestamp": timestamp, "event": row["event"], "content-state": json.loads(row["state"])}
    if row["event"] == "end":
        aps["dismissal-date"] = timestamp + LIVE_DISMISS_AFTER
    else:
        aps["stale-date"] = timestamp + LIVE_STALE_AFTER
    return {"aps": aps}


def widgets_payload() -> dict:
    return {"aps": {"content-available": 1}, "hermes": {"version": 1, "kind": "widgets"}}


def widgets_refresh_minutes(config) -> int:
    """`widgets_refresh_minutes` of apns.json: minutes between two silent pushes per device; 0 disables."""
    value = (config or {}).get("widgets_refresh_minutes", WIDGETS_DEFAULT_MINUTES)
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value or value in (float("inf"), float("-inf")):
        return WIDGETS_DEFAULT_MINUTES
    return max(0, min(WIDGETS_MAX_MINUTES, int(value)))


def is_invalid_token(status, reason) -> bool:
    return status == 410 or reason == "Unregistered" or status == 400 and reason in {"BadDeviceToken", "DeviceTokenNotForTopic"}


# ---------------------------------------------------------------- which process runs the work

def process_mark(pid: int) -> str | None:
    """When a process started ("" when there is none, None when it can't be told). A reused pid has another mark."""
    try:
        found = subprocess.run(["/bin/ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True, timeout=10,
                               env={"LC_ALL": "C", "TZ": "UTC"})
        return " ".join(found.stdout.split())
    except (OSError, subprocess.SubprocessError):
        return None


_this_process = None


def this_process() -> tuple[int, str]:
    global _this_process
    if _this_process is None or _this_process[0] != os.getpid():
        _this_process = (os.getpid(), process_mark(os.getpid()) or "")
    return _this_process


def process_alive(pid: int, mark: str) -> bool:
    now = process_mark(pid)
    if now is not None:
        return now == mark if mark else bool(now)
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except OSError:
        return True


# ---------------------------------------------------------------- storage

class Store:
    def __init__(self, home: Path | None = None):
        self.home = home or data_home()
        self.home.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.path = self.home / "notifications.sqlite"
        if not self.path.exists():
            os.close(os.open(self.path, os.O_CREAT | os.O_WRONLY, 0o600))   # never world-readable, even briefly
        with self.connect() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS devices (
                    installation TEXT NOT NULL, connection TEXT NOT NULL, token TEXT NOT NULL,
                    environment TEXT NOT NULL, registered REAL NOT NULL,
                    PRIMARY KEY (installation, connection));
                CREATE TABLE IF NOT EXISTS outbox (
                    event TEXT NOT NULL, installation TEXT NOT NULL, connection TEXT NOT NULL,
                    profile TEXT NOT NULL, session TEXT NOT NULL, created REAL NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL DEFAULT 0,
                    state TEXT NOT NULL DEFAULT 'pending', reason TEXT,
                    PRIMARY KEY (event, installation, connection));
                CREATE TABLE IF NOT EXISTS device_keys (
                    installation TEXT NOT NULL, connection TEXT NOT NULL, key BLOB NOT NULL,
                    PRIMARY KEY (installation, connection));
                CREATE TABLE IF NOT EXISTS presence (
                    installation TEXT NOT NULL, connection TEXT NOT NULL, profile TEXT NOT NULL,
                    session TEXT NOT NULL, expires REAL NOT NULL,
                    PRIMARY KEY (installation, connection, profile, session));
                CREATE TABLE IF NOT EXISTS tool_log (profile TEXT NOT NULL, created REAL NOT NULL);
                CREATE INDEX IF NOT EXISTS tool_log_profile ON tool_log(profile, created);
                CREATE TABLE IF NOT EXISTS tool_turns (
                    session TEXT NOT NULL, turn TEXT NOT NULL, created REAL NOT NULL,
                    PRIMARY KEY (session, turn));
                CREATE TABLE IF NOT EXISTS cron_notified (
                    profile TEXT NOT NULL, job TEXT NOT NULL, created REAL NOT NULL, PRIMARY KEY (profile, job));
                CREATE TABLE IF NOT EXISTS activities (
                    installation TEXT NOT NULL, connection TEXT NOT NULL, profile TEXT NOT NULL, session TEXT NOT NULL,
                    activity TEXT NOT NULL, token TEXT NOT NULL, environment TEXT NOT NULL, kind TEXT NOT NULL,
                    started_at REAL NOT NULL, registered REAL NOT NULL, expires REAL NOT NULL,
                    last_update REAL NOT NULL DEFAULT 0, last_ts INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (installation, activity));
                CREATE INDEX IF NOT EXISTS activities_session ON activities(profile, session);
                CREATE TABLE IF NOT EXISTS live_queue (
                    installation TEXT NOT NULL, activity TEXT NOT NULL, event TEXT NOT NULL, state TEXT NOT NULL,
                    created REAL NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL DEFAULT 0,
                    PRIMARY KEY (installation, activity, event));
                CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS device_prefs (
                    installation TEXT NOT NULL, connection TEXT NOT NULL, previews INTEGER NOT NULL,
                    routines INTEGER NOT NULL, PRIMARY KEY (installation, connection));
                CREATE TABLE IF NOT EXISTS expected (
                    installation TEXT NOT NULL, connection TEXT NOT NULL, profile TEXT NOT NULL, session TEXT NOT NULL,
                    submission TEXT NOT NULL, digest TEXT NOT NULL, created REAL NOT NULL, turn TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (installation, connection, submission));
                CREATE INDEX IF NOT EXISTS expected_session ON expected(profile, session);
                CREATE TABLE IF NOT EXISTS turns (
                    profile TEXT NOT NULL, session TEXT NOT NULL, turn TEXT NOT NULL, routine INTEGER NOT NULL,
                    started REAL NOT NULL, home TEXT NOT NULL, pid INTEGER NOT NULL, mark TEXT NOT NULL,
                    PRIMARY KEY (profile, session, turn));
                CREATE TABLE IF NOT EXISTS prompts (
                    prompt TEXT PRIMARY KEY, profile TEXT NOT NULL, session TEXT NOT NULL, kind TEXT NOT NULL,
                    deadline REAL NOT NULL, created REAL NOT NULL, home TEXT NOT NULL, pid INTEGER NOT NULL,
                    mark TEXT NOT NULL);
            """)
            # v0.1 -> v0.2: only additive changes. The key lives in its own table so the `devices` table is
            # untouched and v0.1 code (positional INSERT) keeps working against a migrated database.
            self._add_column(db, "outbox", "kind", "TEXT NOT NULL DEFAULT 'turn'")
            self._add_column(db, "outbox", "enc", "TEXT")
            self._add_column(db, "outbox", "title", "TEXT")
            self._add_column(db, "outbox", "prompt", "TEXT")
            self._add_column(db, "outbox", "deadline", "REAL NOT NULL DEFAULT 0")
        self.path.chmod(0o600)

    @staticmethod
    def _add_column(db, table, column, definition):
        if column not in {row["name"] for row in db.execute(f"PRAGMA table_info({table})")}:
            try:
                db.execute(f"ALTER TABLE {table} ADD COLUMN {column} {definition}")
            except sqlite3.OperationalError as error:       # another process migrated first
                if "duplicate column" not in str(error):
                    raise

    @contextmanager
    def connect(self, immediate=False):
        db = sqlite3.connect(self.path, timeout=5)
        db.row_factory = sqlite3.Row
        try:
            db.execute("PRAGMA secure_delete=ON")      # a revoked key/ciphertext is overwritten, not just unlinked
            if immediate:
                db.execute("BEGIN IMMEDIATE")      # takes the write lock now: check-then-insert is atomic
            with db:
                yield db
        finally:
            db.close()

    # -- devices

    def register(self, installation, connection, token, environment, key: bytes | None = None,
                 previews: bool = False, routines: bool = True):
        with self.connect() as db:
            db.execute("INSERT OR REPLACE INTO device_prefs VALUES (?,?,?,?)",
                       (installation, connection, int(previews), int(routines)))
            old = db.execute("SELECT key FROM device_keys WHERE installation=? AND connection=?",
                             (installation, connection)).fetchone()
            db.execute("INSERT INTO devices(installation,connection,token,environment,registered) VALUES (?,?,?,?,?) "
                       "ON CONFLICT(installation,connection) DO UPDATE SET token=excluded.token,"
                       "environment=excluded.environment,registered=excluded.registered",
                       (installation, connection, token, environment, time.time()))
            if key is None:
                db.execute("DELETE FROM device_keys WHERE installation=? AND connection=?", (installation, connection))
            else:
                db.execute("INSERT INTO device_keys VALUES (?,?,?) ON CONFLICT(installation,connection) "
                           "DO UPDATE SET key=excluded.key", (installation, connection, key))
            if (old["key"] if old else None) != key and old is not None:
                # Rotation: a ciphertext made with the previous key can no longer be opened by the app.
                db.execute("UPDATE outbox SET enc=NULL WHERE installation=? AND connection=? AND state='pending'",
                           (installation, connection))

    @staticmethod
    def _drop_orphan_keys(db):
        db.execute("DELETE FROM device_keys WHERE NOT EXISTS (SELECT 1 FROM devices d WHERE "
                   "d.installation=device_keys.installation AND d.connection=device_keys.connection)")

    def revoke(self, installation, connection):
        with self.connect() as db:
            db.execute("DELETE FROM devices WHERE installation=? AND connection=?", (installation, connection))
            db.execute("DELETE FROM device_keys WHERE installation=? AND connection=?", (installation, connection))
            db.execute("DELETE FROM outbox WHERE installation=? AND connection=?", (installation, connection))
            for table in ("presence", "device_prefs", "expected"):
                db.execute(f"DELETE FROM {table} WHERE installation=? AND connection=?", (installation, connection))
            db.execute("DELETE FROM live_queue WHERE EXISTS (SELECT 1 FROM activities a WHERE a.installation=? AND "
                       "a.connection=? AND a.installation=live_queue.installation AND a.activity=live_queue.activity)",
                       (installation, connection))
            db.execute("DELETE FROM activities WHERE installation=? AND connection=?", (installation, connection))
            db.execute("DELETE FROM meta WHERE key=?", (_widgets_key(installation, connection),))

    def devices(self):
        with self.connect() as db:
            return [dict(r) for r in db.execute(
                "SELECT d.installation,d.connection,(k.key IS NOT NULL) AS has_key FROM devices d "
                "LEFT JOIN device_keys k USING(installation,connection)")]

    # -- outbox

    def _insert(self, db, event, profile, session, kind, content, now, only=None, prompt="", deadline=0, soon=None):
        """One outbox row per registered device; the content is encrypted with THAT device's key right here,
        so the outbox never holds clear text. `only`: the devices to tell (None: all). `soon`: the devices told at
        once, the others after a pause in which the question may be answered elsewhere (None: all at once)."""
        count = 0
        for device in db.execute("SELECT d.installation,d.connection,k.key,p.previews,p.routines FROM devices d "
                                  "LEFT JOIN device_keys k USING(installation,connection) "
                                  "LEFT JOIN device_prefs p USING(installation,connection)").fetchall():
            target = (device["installation"], device["connection"])
            if only is not None and target not in only or only is None and kind == "routine" and device["routines"] == 0:
                continue
            shown = "turn" if kind == "routine" else kind
            row = {"event": event, "connection": device["connection"], "profile": profile, "session": session,
                   "kind": shown, "prompt": prompt}
            clear = content_for(shown, content, bool(device["previews"]))
            enc = seal(device["key"], row, clear) if device["key"] and clear else None
            cursor = db.execute(
                "INSERT OR IGNORE INTO outbox(event,installation,connection,profile,session,created,kind,enc,prompt,"
                "deadline,next_attempt) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                (event, *target, profile, session, now, shown, enc, prompt or None, deadline or 0,
                 now + PROMPT_GRACE if soon is not None and target not in soon else 0))
            count += cursor.rowcount
        return count

    def enqueue(self, event, profile, session, kind="turn", content=None, only=None):
        now = time.time()
        with self.connect() as db:
            count = self._insert(db, event, profile, session, kind, content, now, only)
            db.execute("DELETE FROM outbox WHERE created < ?", (now - MAX_AGE,))
            return count

    def pending(self):
        now = time.time()
        with self.connect() as db:
            db.execute("DELETE FROM outbox WHERE created < ?", (now - MAX_AGE,))
            # A question nobody can answer any more is not worth an alert.
            db.execute("UPDATE outbox SET state='failed',reason='deadline',enc=NULL WHERE state='pending' "
                       "AND deadline > 0 AND deadline <= ? AND kind IN ('approval','question','answer')", (now,))
            return [dict(row) for row in db.execute(
                "SELECT o.*,d.token,d.environment FROM outbox o JOIN devices d USING(installation,connection) "
                "WHERE o.state='pending' AND o.next_attempt <= ? AND o.created >= ? ORDER BY o.created LIMIT 50",
                (now, now - MAX_AGE))]

    def _invalidate_device(self, db, row, invalidated_at=None):
        # A delayed 410 for an older registration must not remove a refreshed token.
        cutoff = invalidated_at / 1000 if invalidated_at else time.time()
        db.execute("DELETE FROM devices WHERE installation=? AND connection=? AND token=? AND registered<=?",
                   (row["installation"], row["connection"], row["token"], cutoff))
        self._drop_orphan_keys(db)

    def resolve(self, row, status, reason="", invalidated_at=None):
        identity = (row["event"], row["installation"], row["connection"])
        with self.connect() as db:
            if status == 410 or status == 400 and reason in {"BadDeviceToken", "DeviceTokenNotForTopic"}:
                self._invalidate_device(db, row, invalidated_at)
            if status == 200:
                state, next_attempt = "sent", 0
            elif status in {0, 403, 429, 500, 503}:
                state = "pending"
                next_attempt = time.time() + min(3600, 5 * 2 ** min(row["attempts"], 10))
            else:
                state, next_attempt = "failed", 0
            # A delivered or abandoned row keeps no ciphertext.
            db.execute("UPDATE outbox SET state=?,reason=?,attempts=attempts+1,next_attempt=?,"
                       "enc=CASE WHEN ?='pending' THEN enc ELSE NULL END "
                       "WHERE event=? AND installation=? AND connection=? AND state='pending'",
                       (state, reason[:100], next_attempt, state, *identity))
            if status == 403 or status == 200:      # the last answer about the key itself, for /status
                db.execute("INSERT OR REPLACE INTO meta VALUES ('apple',?)", (reason[:100] if status == 403 else "",))

    # -- Live Activities (CONTRACT-LIVE §1-§2)

    def put_activity(self, installation, connection, profile, session, activity, token, environment, kind, started_at, now=None):
        """Register (or replace) a Live Activity. Expired registrations are purged on every write.
        Returns the expiry (epoch seconds)."""
        now = now or time.time()
        expires = now + LIVE_TTL
        with self.connect() as db:
            self._purge_activities(db, now)
            db.execute("INSERT INTO activities(installation,connection,profile,session,activity,token,environment,kind,"
                       "started_at,registered,expires) VALUES (?,?,?,?,?,?,?,?,?,?,?) "
                       "ON CONFLICT(installation,activity) DO UPDATE SET connection=excluded.connection,"
                       "profile=excluded.profile,session=excluded.session,token=excluded.token,"
                       "environment=excluded.environment,kind=excluded.kind,started_at=excluded.started_at,"
                       "registered=excluded.registered,expires=excluded.expires",
                       (installation, connection, profile, session, activity, token, environment, kind,
                        float(started_at), now, expires))
        return expires

    @staticmethod
    def _purge_activities(db, now):
        db.execute("DELETE FROM activities WHERE expires <= ?", (now,))
        db.execute("DELETE FROM live_queue WHERE NOT EXISTS (SELECT 1 FROM activities a WHERE "
                   "a.installation=live_queue.installation AND a.activity=live_queue.activity)")

    def delete_activity(self, installation, activity):
        with self.connect() as db:
            db.execute("DELETE FROM live_queue WHERE installation=? AND activity=?", (installation, activity))
            db.execute("DELETE FROM activities WHERE installation=? AND activity=?", (installation, activity))

    def activities(self, now=None):
        now = now or time.time()
        with self.connect() as db:
            return [dict(r) for r in db.execute("SELECT * FROM activities WHERE expires > ? ORDER BY registered", (now,))]

    def activities_for(self, profile, session, kind="reply", now=None):
        now = now or time.time()
        with self.connect() as db:
            return [dict(r) for r in db.execute(
                "SELECT * FROM activities WHERE profile=? AND session=? AND kind=? AND expires > ?",
                (profile, session, kind, now))]

    def enqueue_live(self, activity, event, state, now=None) -> bool:
        """Queue one event for an activity. `update` rows are coalesced (a newer one replaces the pending one) and
        dropped once an `end` is pending; `end` removes any pending update and is never ignored."""
        now = now or time.time()
        with self.connect(immediate=True) as db:
            if not db.execute("SELECT 1 FROM activities WHERE installation=? AND activity=? AND expires > ?",
                              (activity["installation"], activity["activity"], now)).fetchone():
                return False
            if event == "update":
                if db.execute("SELECT 1 FROM live_queue WHERE installation=? AND activity=? AND event='end'",
                              (activity["installation"], activity["activity"])).fetchone():
                    return False
            else:
                db.execute("DELETE FROM live_queue WHERE installation=? AND activity=? AND event='update'",
                           (activity["installation"], activity["activity"]))
            db.execute("INSERT OR REPLACE INTO live_queue(installation,activity,event,state,created) VALUES (?,?,?,?,?)",
                       (activity["installation"], activity["activity"], event, json.dumps(state, ensure_ascii=False, separators=(",", ":")), now))
            return True

    def pending_live(self, now=None):
        """Events ready to leave: `end` first; an `update` only if 5 s elapsed since the last update was sent."""
        now = now or time.time()
        with self.connect() as db:
            self._purge_activities(db, now)
            return [dict(r) for r in db.execute(
                "SELECT q.installation,q.activity,q.event,q.state,q.created,q.attempts,a.connection,a.profile,a.session,"
                "a.token,a.environment,a.started_at,a.last_update,a.last_ts FROM live_queue q JOIN activities a "
                "USING(installation,activity) WHERE q.next_attempt <= ? AND "
                "(q.event='end' OR ? - a.last_update >= ?) ORDER BY (q.event='end') DESC, q.created LIMIT 50",
                (now, now, LIVE_UPDATE_INTERVAL))]

    def resolve_live(self, row, status, reason="", now=None):
        """Outcome of one APNs call. 200: done (an `end` also forgets the activity). Invalid token: the activity is
        forgotten. 0/403/429/5xx: ONE more attempt later, then the event is dropped. Anything else: dropped."""
        now = now or time.time()
        where = (row["installation"], row["activity"], row["event"], row["created"])
        with self.connect() as db:
            if status == 200:
                db.execute("DELETE FROM live_queue WHERE installation=? AND activity=? AND event=? AND created=?", where)
                if row["event"] == "end":
                    db.execute("DELETE FROM live_queue WHERE installation=? AND activity=?", where[:2])
                    db.execute("DELETE FROM activities WHERE installation=? AND activity=?", where[:2])
                else:
                    db.execute("UPDATE activities SET last_update=?,last_ts=MAX(last_ts,?) WHERE installation=? AND activity=?",
                               (now, int(row.get("timestamp") or 0), *where[:2]))
                return
            if is_invalid_token(status, reason):
                # A delayed 410 for an older token must not remove an activity that registered a fresh one.
                if db.execute("SELECT 1 FROM activities WHERE installation=? AND activity=? AND token=?",
                              (*where[:2], row["token"])).fetchone():
                    db.execute("DELETE FROM live_queue WHERE installation=? AND activity=?", where[:2])
                    db.execute("DELETE FROM activities WHERE installation=? AND activity=?", where[:2])
                else:
                    db.execute("DELETE FROM live_queue WHERE installation=? AND activity=? AND event=? AND created=?", where)
                return
            if status in {0, 403, 429, 500, 503} and row["attempts"] < 1:
                db.execute("UPDATE live_queue SET attempts=attempts+1,next_attempt=? WHERE installation=? AND activity=? "
                           "AND event=? AND created=?", (now + LIVE_RETRY_DELAY, *where))
            else:
                db.execute("DELETE FROM live_queue WHERE installation=? AND activity=? AND event=? AND created=?", where)

    # -- silent widget refresh (CONTRACT-LIVE §5)

    def claim_widget_pushes(self, interval_seconds, now=None):
        """Devices whose last silent push is older than the interval; each one is stamped NOW (at most once per
        interval, even if Apple then fails). A device never seen before is only stamped, not pushed: a restart or an
        upgrade never fires a burst. Stamps of vanished devices are forgotten."""
        now = now or time.time()
        due = []
        with self.connect(immediate=True) as db:
            keys = set()
            for device in db.execute("SELECT installation,connection,token,environment,registered FROM devices").fetchall():
                key = _widgets_key(device["installation"], device["connection"])
                keys.add(key)
                row = db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
                try:
                    last = float(row["value"]) if row else None
                except ValueError:
                    last = None
                if last is None or last > now + 60:          # unknown, or the clock went backwards: restart the interval
                    db.execute("INSERT OR REPLACE INTO meta VALUES (?,?)", (key, repr(now)))
                elif now - last >= interval_seconds:
                    db.execute("INSERT OR REPLACE INTO meta VALUES (?,?)", (key, repr(now)))
                    due.append(dict(device))
            for row in db.execute("SELECT key FROM meta WHERE key LIKE 'widgets:%'").fetchall():
                if row["key"] not in keys:
                    db.execute("DELETE FROM meta WHERE key=?", (row["key"],))
        return due

    def resolve_device(self, device, status, reason="", invalidated_at=None):
        """Apple's answer to a push addressed to a device (not to an outbox row): an invalid token removes it."""
        if is_invalid_token(status, reason):
            with self.connect() as db:
                self._invalidate_device(db, device, invalidated_at)

    # -- presence (CONTRACT §3)

    def set_presence(self, installation, connection, profile, session, ttl):
        now = time.time()
        lo, hi = PRESENCE_TTL
        ttl = max(lo, min(hi, int(ttl)))
        with self.connect() as db:
            db.execute("DELETE FROM presence WHERE expires <= ?", (now,))
            db.execute("INSERT INTO presence VALUES (?,?,?,?,?) ON CONFLICT(installation,connection,profile,session) "
                       "DO UPDATE SET expires=excluded.expires", (installation, connection, profile, session, now + ttl))

    def clear_presence(self, installation, connection, profile, session):
        with self.connect() as db:
            key = (installation, connection, profile, session)
            db.execute("DELETE FROM presence WHERE installation=? AND connection=? AND profile=? AND session=?", key)
            # A question that waited while its chat was open is due now.
            db.execute("UPDATE outbox SET next_attempt=0 WHERE installation=? AND connection=? AND profile=? AND session=? "
                       "AND state='pending' AND attempts=0 AND kind IN ('approval','question','answer')", key)

    def suppress_if_present(self, row) -> bool:
        """Called right before sending. While THIS phone shows the conversation, a reply alert is dropped (it has
        been read) and a question waits: if the chat closes without an answer, the alert still goes out."""
        kind = row.get("kind", "turn")
        if kind not in {"turn", "failed", *LIVE_WAITING} or not row["session"]:
            return False
        with self.connect() as db:
            here = db.execute("SELECT expires FROM presence WHERE installation=? AND connection=? AND profile=? "
                              "AND session=? AND expires > ?",
                              (row["installation"], row["connection"], row["profile"], row["session"], time.time())).fetchone()
            if here:
                change = ("next_attempt=?", here["expires"]) if kind in LIVE_WAITING else ("state='suppressed',reason=?,enc=NULL", "presence")
                db.execute(f"UPDATE outbox SET {change[0]} WHERE event=? AND installation=? AND connection=? AND state='pending'",
                           (change[1], row["event"], row["installation"], row["connection"]))
            return bool(here)

    # -- replies a phone is waiting for

    def expect(self, installation, connection, profile, session, submission, digest="", current=False, now=None):
        """The phone is sending this message and wants to know how the reply ends. `current`: it went into the run
        already going, so that run's end is the news."""
        now = now or time.time()
        with self.connect(immediate=True) as db:
            db.execute("DELETE FROM expected WHERE created < ?", (now - MAX_AGE,))
            if db.execute("INSERT OR IGNORE INTO expected(installation,connection,profile,session,submission,digest,created) "
                          "VALUES (?,?,?,?,?,?,?)", (installation, connection, profile, session, submission, digest, now)).rowcount == 0 and not current:
                return
            # The reply can start before this request arrives: tie it to a turn that began a moment ago.
            turn = db.execute("SELECT turn FROM turns WHERE profile=? AND session=? AND routine=0 AND started > ? "
                              "ORDER BY started DESC LIMIT 1", (profile, session, 0 if current else now - LATE_EXPECT)).fetchone()
            if turn and not db.execute("SELECT 1 FROM expected WHERE installation=? AND connection=? AND turn=?",
                                       (installation, connection, turn["turn"])).fetchone():
                db.execute("UPDATE expected SET turn=? WHERE installation=? AND connection=? AND submission=?",
                           (turn["turn"], installation, connection, submission))

    def forget_expected(self, installation, submission):
        with self.connect() as db:
            db.execute("DELETE FROM expected WHERE installation=? AND submission=?", (installation, submission))

    @staticmethod
    def _claim(db, profile, session, turn, digest=""):
        """Tie the oldest waiting message of each phone to this turn, the one with the same text first."""
        db.execute("UPDATE expected SET turn=? WHERE rowid IN (SELECT id FROM (SELECT rowid AS id, ROW_NUMBER() OVER "
                   "(PARTITION BY installation,connection ORDER BY (digest<>'' AND digest=?) DESC, rowid) AS place "
                   "FROM expected WHERE profile=? AND session=? AND turn='') WHERE place=1)", (turn, digest, profile, session))

    def begin_turn(self, profile, session, turn, home="", routine=0, digest="", now=None):
        now, (pid, mark) = now or time.time(), this_process()
        with self.connect(immediate=True) as db:
            db.execute("DELETE FROM turns WHERE started < ?", (now - MAX_AGE,))
            db.execute("INSERT OR REPLACE INTO turns VALUES (?,?,?,?,?,?,?,?)",
                       (profile, session, turn, routine, now, str(home), pid, mark))
            if not routine:
                self._claim(db, profile, session, turn, digest)

    def end_turn(self, profile, session, turn):
        """(routine flag, phones waiting for this reply); the turn and their requests are forgotten."""
        with self.connect(immediate=True) as db:
            row = db.execute("SELECT routine FROM turns WHERE profile=? AND session=? AND turn=?", (profile, session, turn)).fetchone()
            if row is None:      # the plugin was loaded while this turn was running
                self._claim(db, profile, session, turn)
            waiting = {(r["installation"], r["connection"]) for r in db.execute(
                "SELECT installation,connection FROM expected WHERE profile=? AND session=? AND turn=?", (profile, session, turn))}
            db.execute("DELETE FROM expected WHERE profile=? AND session=? AND turn=?", (profile, session, turn))
            db.execute("DELETE FROM turns WHERE profile=? AND session=? AND turn=?", (profile, session, turn))
            return (row["routine"] if row else 0), waiting

    # -- questions only a person can answer

    def open_prompt(self, prompt, profile, session, kind, content, deadline=0, home="", now=None):
        now, (pid, mark) = now or time.time(), this_process()
        with self.connect(immediate=True) as db:
            if db.execute("INSERT OR IGNORE INTO prompts VALUES (?,?,?,?,?,?,?,?,?)",
                          (prompt, profile, session, kind, deadline or 0, now, str(home), pid, mark)).rowcount == 0:
                return 0
            soon = {(r["installation"], r["connection"]) for r in db.execute(
                "SELECT e.installation,e.connection FROM expected e JOIN turns t USING(profile,session,turn) "
                "WHERE e.profile=? AND e.session=?", (profile, session))}
            return self._insert(db, str(uuid.uuid5(uuid.NAMESPACE_URL, "hermes-ios-prompt:" + prompt)), profile, session,
                                kind, content, now, prompt=prompt, deadline=deadline, soon=soon)

    def settle_prompt(self, prompt, timed_out=False, content=None, now=None):
        """The question is closed. Alerts not sent yet are dropped, those on a phone are replaced ("time ran out")
        or removed (answered). Returns the kind of the question, or None when it was unknown."""
        now = now or time.time()
        with self.connect(immediate=True) as db:
            row = db.execute("SELECT * FROM prompts WHERE prompt=?", (prompt,)).fetchone()
            if row is None:
                return None
            db.execute("DELETE FROM prompts WHERE prompt=?", (prompt,))
            timed_out = timed_out or 0 < row["deadline"] <= now + 1
            told = set()
            for alert in db.execute("SELECT installation,connection,state,next_attempt FROM outbox WHERE prompt=? "
                                     "AND kind IN ('approval','question','answer')", (prompt,)).fetchall():
                # A row that is due may be on its way to Apple this very moment.
                if alert["state"] == "sent" or alert["state"] == "pending" and alert["next_attempt"] <= now or timed_out and alert["state"] == "failed":
                    told.add((alert["installation"], alert["connection"]))
            db.execute("UPDATE outbox SET state='cancelled',reason='settled',enc=NULL WHERE prompt=? AND state='pending'", (prompt,))
            if told:
                kind = "clear" if not timed_out else "expired" if row["kind"] == "approval" else "unanswered"
                self._insert(db, str(uuid.uuid5(uuid.NAMESPACE_URL, "hermes-ios-settled:" + prompt)), row["profile"],
                             row["session"], kind, None if kind == "clear" else content, now, only=told, prompt=prompt)
            return row["kind"]

    # -- work that died with its Hermes process

    def lost_work(self, alive=None):
        """Forget (and return) the turns and questions whose process is gone: nothing will ever end them."""
        alive = alive or process_alive
        with self.connect() as db:
            owners = {(r["pid"], r["mark"]) for table in ("turns", "prompts") for r in db.execute(f"SELECT DISTINCT pid,mark FROM {table}")}
        gone = [owner for owner in owners if not alive(*owner)]
        turns, prompts = [], []
        with self.connect(immediate=True) as db:
            for owner in gone:
                prompts += [dict(r) for r in db.execute("SELECT * FROM prompts WHERE pid=? AND mark=?", owner)]
                for row in db.execute("SELECT * FROM turns WHERE pid=? AND mark=?", owner).fetchall():
                    key = (row["profile"], row["session"], row["turn"])
                    waiting = {(r["installation"], r["connection"]) for r in db.execute(
                        "SELECT installation,connection FROM expected WHERE profile=? AND session=? AND turn=?", key)}
                    db.execute("DELETE FROM expected WHERE profile=? AND session=? AND turn=?", key)
                    turns.append({**dict(row), "waiting": waiting})
                db.execute("DELETE FROM turns WHERE pid=? AND mark=?", owner)
        return turns, prompts

    # -- the process that talks to Apple

    def beat(self, now=None):
        with self.connect() as db:
            db.execute("INSERT OR REPLACE INTO meta VALUES ('sender',?)", (repr(now or time.time()),))

    def sender_alive(self, now=None) -> bool:
        with self.connect() as db:
            row = db.execute("SELECT value FROM meta WHERE key='sender'").fetchone()
        return bool(row) and abs((now or time.time()) - float(row["value"])) < SENDER_FRESH

    def apple_problem(self) -> str:
        with self.connect() as db:
            row = db.execute("SELECT value FROM meta WHERE key='apple'").fetchone()
        return row["value"] if row else ""

    # -- ios_notify (CONTRACT §4, §7b)

    def enqueue_tool(self, profile, session, turn_session, turn, content, now=None):
        """Atomically: devices exist? limits? then count the call, queue it, and mark the turn so the automatic
        notification of the same turn is dropped. Returns {"ok": True, "queued": n} or {"ok": False, "error": ..}."""
        now = now or time.time()
        with self.connect(immediate=True) as db:
            if not db.execute("SELECT 1 FROM devices LIMIT 1").fetchone():
                return {"ok": False, "error": "no_device"}
            db.execute("DELETE FROM tool_log WHERE created < ?", (now - 2 * 86400,))
            for window, limit, name in ((3600, TOOL_PER_HOUR, "hour"), (86400, TOOL_PER_DAY, "day")):
                used = db.execute("SELECT COUNT(*), MIN(created) FROM tool_log WHERE profile=? AND created > ?",
                                  (profile, now - window)).fetchone()
                if used[0] >= limit:
                    return {"ok": False, "error": "limit_" + name, "retry_in": int(used[1] + window - now) + 1}
            db.execute("INSERT INTO tool_log VALUES (?,?)", (profile, now))        # counted when queued
            queued = self._insert(db, str(uuid.uuid4()), profile, session, "tool", content, now)
            if turn_session:     # the turn that called the tool, whether or not the tap opens it
                db.execute("INSERT OR REPLACE INTO tool_turns VALUES (?,?,?)", (turn_session, turn or "", now))
            return {"ok": True, "queued": queued}

    def consume_tool_turn(self, session, turn) -> bool:
        """True (and forget it) if ios_notify served during this turn of this session. The hook fires once per
        turn and turns of a session are serial, so a marker without a known turn id belongs to the turn that
        is ending now."""
        now = time.time()
        with self.connect() as db:
            db.execute("DELETE FROM tool_turns WHERE created < ?", (now - TURN_MARKER_AGE,))
            cursor = db.execute("DELETE FROM tool_turns WHERE session=? AND (turn=? OR turn='')", (session, turn or ""))
            return cursor.rowcount > 0


    # -- cron runs that used ios_notify: their bot-chat delivery must not notify a second time

    def note_cron_run(self, profile, job_name, used_tool):
        with self.connect() as db:
            db.execute("DELETE FROM cron_notified WHERE profile=? AND job=?", (profile, job_name))
            if used_tool:
                db.execute("INSERT INTO cron_notified VALUES (?,?,?)", (profile, job_name, time.time()))

    def consume_cron_delivery(self, profile, user_message) -> bool:
        """True (once) when `user_message` is the bot-chat delivery of a cron run that already notified."""
        now, text = time.time(), str(user_message or "")
        with self.connect() as db:
            db.execute("DELETE FROM cron_notified WHERE created < ?", (now - CRON_DELIVERY_WINDOW,))
            for row in db.execute("SELECT job FROM cron_notified WHERE profile=?", (profile,)).fetchall():
                if text.startswith('[Cronjob "' + row["job"] + '" output'):
                    db.execute("DELETE FROM cron_notified WHERE profile=? AND job=?", (profile, row["job"]))
                    return True
        return False


# ---------------------------------------------------------------- Hermes hook

def _note_cron_run(session_id, turn_id, assistant_response, profile, store):
    """A cron run ended. If it used ios_notify, remember its job so that the Bot Chat turn which receives the
    output (`[Cronjob "<name>" output ...]`) does not produce a second notification."""
    match = re.fullmatch(r"cron_([0-9a-f]+)_\d{8}_\d{6}", session_id or "")
    if not match:
        return
    from cron.jobs import get_job
    job = get_job(match.group(1)) or {}
    name = job.get("name")
    if isinstance(name, str) and name:
        used = store.consume_tool_turn(session_id, turn_id)
        store.note_cron_run(profile, name, used and str(assistant_response or "").strip() != "[SILENT]")


def _message_text(message) -> str:
    """The words of a user message, whether it is plain text or a list of parts."""
    if isinstance(message, list):
        return " ".join(str(part.get("text") or "") for part in message if isinstance(part, dict))
    return message if isinstance(message, str) else ""


def text_digest(text) -> str:
    text = re.sub(r"\s+", " ", str(text or "")).strip()
    return hashlib.sha256(text.encode()).hexdigest() if text else ""


def conversation_info(home, session_id) -> tuple[str, str]:
    """(source, title) of a stored conversation, ("", "") when it isn't there."""
    try:
        from persistence_assembly import open_persistence_reader
    except ImportError:      # Hermes before 1.0
        from hermes_state import SessionDB
        db = SessionDB(Path(home) / "state.db", read_only=True)
        try:
            row = db.get_session(session_id) or {}
        finally:
            db.close()
        return row.get("source") or "", row.get("title") or ""
    with open_persistence_reader(Path(home)) as store:
        row = store.sessions.get(session_id)
        return (row.source or "", row.title or "") if row else ("", "")


# Every hook hands a small job to ONE background thread and returns None at once: a hook never delays, changes or
# breaks a turn, and the events of a conversation stay in order. The thread writes to SQLite, another process or
# task delivers to Apple.

_pool = None
_lock = threading.Lock()
_waiting = 0
_stores: dict = {}
_answers: dict = {}      # (session, turn) -> last reply text, in memory only until the turn ends


def _store_at(home):
    key = str(home)
    store = _stores.get(key)
    if store is None:
        store = _stores[key] = Store(Path(home))
    return store


def _run(job, store_home, args):
    global _waiting
    try:
        job(_store_at(store_home), *args)
    except Exception as error:      # never any content, token or path
        log.warning("Push event could not be recorded (%s)", type(error).__name__)
    finally:
        with _lock:
            _waiting -= 1


def _submit(job, *args, optional=False):
    """Never blocks, never raises. `job(store, home, profile, *args)`; an optional one is dropped under load."""
    global _pool, _waiting
    try:
        from hermes_constants import get_hermes_home, profile_name_for_home
        home = get_hermes_home()
        profile = profile_name_for_home(home)     # resolved here: the worker thread does not share context variables
        if not profile:
            return
        store_home = data_home()
        with _lock:
            if optional and _waiting >= LIVE_QUEUE_LIMIT:
                return
            if _pool is None:
                _pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="hermes-ios-push")
            _waiting += 1
            pool = _pool
        try:
            pool.submit(_run, job, store_home, (home, profile, *args))
        except Exception:
            with _lock:
                _waiting -= 1
    except Exception:
        pass


def flush_hooks(timeout: float = 10.0) -> bool:
    """Wait until every job handed to the hook thread so far has run (tests, orderly shutdown)."""
    pool = _pool
    if pool is None:
        return True
    try:
        pool.submit(lambda: None).result(timeout)
        return True
    except Exception:
        return False


def _tell_live(store, home, profile, session, event, phase, detail):
    activities = store.activities_for(profile, session, "reply")
    if activities:
        title = agent_display_name(home, profile)
        for activity in activities:
            store.enqueue_live(activity, event, live_state(phase, title, detail, activity["started_at"]))


def _tool_job(store, home, profile, session, tool_name):
    _tell_live(store, home, profile, session, "update", "working", tool_label(tool_name))


def _begin_job(store, home, profile, session, turn, text):
    routine = 0
    if ROUTINE.match(text):      # 2: the routine already sent its own ios_notify
        routine = 2 if store.consume_cron_delivery(profile, text) else 1
    store.begin_turn(profile, session, turn, home, routine, text_digest(text))


def _end_job(store, home, profile, session, turn, outcome):
    answer = _answers.pop((session, turn), "")
    if outcome == "unfinished":      # ran out of steps: what it wrote is the reply, nothing written is a failure
        outcome = "done" if answer.strip() else "failed"
    _tell_live(store, home, profile, session, "end", outcome, LIVE_END[outcome])
    routine, waiting = store.end_turn(profile, session, turn)
    notified = store.consume_tool_turn(session, turn)
    if outcome == "stopped" or outcome == "done" and (notified or routine == 2) or not (routine or waiting):
        return
    source, title = conversation_info(home, session)
    if source not in PHONE_SOURCES:
        return
    content = {"agent": agent_display_name(home, profile), "conversation": title,
               "preview": make_preview(answer) if outcome == "done" else ""}
    event = str(uuid.uuid5(uuid.NAMESPACE_URL, f"hermes-ios:{profile}:{session}:{turn}"))
    kind = outcome if outcome in {"failed", "restarted"} else "routine" if routine else "turn"
    store.enqueue(event, profile, session, kind, content, only=None if routine else waiting)


def _prompt_job(store, home, profile, session, kind, prompt, params):
    source, title = conversation_info(home, session)
    if source not in PHONE_SOURCES:
        return
    shown = PROMPT_KINDS.get(kind, "answer")
    deadline = params.get("deadline_at")
    deadline = float(deadline) if isinstance(deadline, (int, float)) and not isinstance(deadline, bool) else 0
    content = {"agent": agent_display_name(home, profile), "conversation": title, "prompt": prompt, "deadline": deadline}
    if shown == "approval":
        content["command"] = safe_command(params.get("command"))
    elif shown == "question":
        content["preview"] = make_preview(params.get("question"))
    store.open_prompt(prompt, profile, session, shown, content, deadline, home)
    _tell_live(store, home, profile, session, "update", "waiting", LIVE_WAITING[shown])


def _settled_job(store, home, profile, session, prompt, timed_out):
    if store.settle_prompt(prompt, timed_out, {"agent": agent_display_name(home, profile)}):
        _tell_live(store, home, profile, session, "update", "working", LIVE_WORKING)


def on_pre_llm_call(*, session_id="", turn_id="", user_message="", platform="", **kwargs):
    """A turn starts."""
    if session_id and turn_id and platform != "cron":
        _submit(_begin_job, session_id, turn_id, _message_text(user_message))
    return None


def on_pre_tool_call(*, tool_name="", session_id="", **kwargs):
    """Only the tool NAME is read, arguments and results are never touched. Never blocks, modifies or approves."""
    if session_id and isinstance(session_id, str):
        _submit(_tool_job, session_id, tool_name if isinstance(tool_name, str) else "", optional=True)
    return None


def on_post_llm_call(*, session_id="", turn_id="", assistant_response="", platform="", **kwargs):
    """Keeps the reply until `on_session_end` says how the turn really ended."""
    try:
        if platform == "cron":      # internal: its delivery to a conversation is the turn that notifies
            from hermes_constants import get_hermes_home, profile_name_for_home
            profile = profile_name_for_home(get_hermes_home())
            if profile and session_id and turn_id:
                _note_cron_run(session_id, turn_id, assistant_response, profile, Store())
        elif session_id and turn_id:
            _answers[(session_id, turn_id)] = str(assistant_response or "")
            while len(_answers) > LIVE_QUEUE_LIMIT:      # turns that never reported an end
                _answers.pop(next(iter(_answers)), None)
    except Exception as error:      # a hook never raises into Hermes; the type is logged, never the content
        log.warning("Reply could not be recorded (%s)", type(error).__name__)
    return None


def turn_outcome(completed, failed, interrupted, reason) -> str:
    """Hermes names the system part that cut a turn short, "interrupted_by_system(gateway_shutdown)". Only an
    interruption without a name is a person's Stop."""
    if interrupted:
        issuer = re.search(r"\((\w+)\)$", str(reason or ""))
        return "stopped" if issuer is None else "restarted" if "shutdown" in issuer[1] or "restart" in issuer[1] else "failed"
    return "failed" if failed else "done" if completed else "unfinished"


def on_session_end(*, session_id="", turn_id="", completed=None, failed=None, interrupted=None, turn_exit_reason="",
                   platform="", **kwargs):
    """The authoritative end of a turn."""
    if session_id and turn_id and platform != "cron":
        _submit(_end_job, session_id, turn_id, turn_outcome(completed, failed, interrupted, turn_exit_reason))
    return None


def on_session_prompt(*, session_id="", kind="", prompt_id="", params=None, **kwargs):
    """An agent waits for a person."""
    if session_id and prompt_id:
        _submit(_prompt_job, session_id, str(kind), str(prompt_id), dict(params) if isinstance(params, dict) else {})
    return None


def on_session_prompt_settled(*, session_id="", prompt_id="", reason="", **kwargs):
    """The question was answered, withdrawn, or ran out of time (told by its deadline)."""
    if session_id and prompt_id:
        _submit(_settled_job, session_id, str(prompt_id), "time" in str(reason).lower() or "expired" in str(reason).lower())
    return None


def notify_update(home, profile, session, submission, text):
    """An agent wrote an update in its main chat without a turn there (the notice-view plugin files it)."""
    content = {"agent": agent_display_name(home, profile), "conversation": conversation_info(home, session)[1],
               "preview": make_preview(text)}
    event = str(uuid.uuid5(uuid.NAMESPACE_URL, f"hermes-ios:update:{profile}:{submission}"))
    return _store_at(data_home()).enqueue(event, profile, session, "routine", content)


def report_lost_work(store, alive=None):
    """Hermes restarted during some work: say so instead of leaving a phone waiting for ever."""
    turns, prompts = store.lost_work(alive)
    for row in prompts:
        agent = agent_display_name(row["home"] or ".", row["profile"])
        store.settle_prompt(row["prompt"], True, {"agent": agent})
    for row in turns:
        home = row["home"] or "."
        _tell_live(store, home, row["profile"], row["session"], "end", "restarted", LIVE_END["restarted"])
        if row["waiting"]:
            event = str(uuid.uuid5(uuid.NAMESPACE_URL, f'hermes-ios:{row["profile"]}:{row["session"]}:{row["turn"]}'))
            store.enqueue(event, row["profile"], row["session"], "restarted",
                          {"agent": agent_display_name(home, row["profile"])}, only=row["waiting"])


# ---------------------------------------------------------------- settings
#
# apns.json holds no secret. Either `key_path` names a key file on this server, or `vault` says how a password
# manager starts the sender with the key in its environment (see push_sender.py and docs/NOTIFICATIONS.md).

SENDER_ENV = {"key_id": "HERMES_APNS_KEY_ID", "team_id": "HERMES_APNS_TEAM_ID", "key": "HERMES_APNS_KEY"}


def _vault_settings(config) -> bool:
    vault = config.get("vault")
    if not isinstance(vault, dict) or not re.fullmatch(r"[A-Za-z0-9_-]{4,100}", str(vault.get("credential") or "")):
        return False
    command = Path(str(vault.get("command") or ""))
    return (command.is_absolute() and os.access(command, os.X_OK) and command.is_file()
            and all(re.fullmatch(r"[A-Za-z0-9_]{1,64}", str(vault.get(name) or "")) for name in SENDER_ENV))


def read_config(home: Path | None = None) -> dict:
    try:
        config = json.loads(((home or data_home()) / "apns.json").read_text())
        return config if isinstance(config, dict) else {}
    except (OSError, ValueError):
        return {}


def load_settings(home: Path | None = None):
    """The usable settings, or None. Checks what can be checked without disclosing anything."""
    config = read_config(home)
    try:
        if not re.fullmatch(r"[A-Za-z0-9.-]{3,155}", config.setdefault("topic", TOPIC)):
            return None
        import h2  # HTTP/2 is required by APNs; report missing server dependency as not ready.
        import jwt
        if "vault" in config:
            return config if _vault_settings(config) else None
        if not all(isinstance(config.get(k), str) and config[k] for k in ("team_id", "key_id", "key_path")):
            return None
        key = Path(config["key_path"]).expanduser()
        if not key.is_absolute() or not key.is_file():
            return None
        jwt.encode({"iss": config["team_id"], "iat": int(time.time())}, key.read_text(), algorithm="ES256", headers={"kid": config["key_id"]})
        return config
    except Exception:
        return None


def status(home: Path | None = None) -> dict:
    """What the app shows: whether an alert would reach Apple now, and otherwise what is missing."""
    settings, problem = load_settings(home), None
    if settings is None:
        problem = "not_configured"
    else:
        store = Store(home)
        if store.apple_problem():
            problem = "key_refused"
        elif "vault" in settings and not store.sender_alive():
            problem = "sender_stopped"
    return {"version": 1, "ready": problem is None, "problem": problem,
            "features": ["prompts", "expected", "preferences", "test"]}


def pem_from(value: str) -> str:
    """A .p8 key from its stored form: the whole file, or only its base64 body without header and line breaks."""
    if "BEGIN" in value:
        return value.replace("\\n", "\n")
    body = re.sub(r"\s+", "", value)
    return "-----BEGIN PRIVATE KEY-----\n" + "\n".join(body[i:i + 64] for i in range(0, len(body), 64)) + "\n-----END PRIVATE KEY-----\n"


class APNs:
    """`config` names the key file (`key_path`) or carries the key itself (`key`, only in the sender's memory)."""

    def __init__(self, config, client):
        self.config, self.client = config, client
        self.topic = config.get("topic") or TOPIC
        self.token, self.issued = "", 0

    def bearer(self):
        if time.time() - self.issued > 45 * 60:
            import jwt
            key = self.config.get("key") or Path(self.config["key_path"]).expanduser().read_text()
            self.issued = int(time.time())
            self.token = jwt.encode({"iss": self.config["team_id"], "iat": self.issued}, key, algorithm="ES256",
                                    headers={"kid": self.config["key_id"]})
        return self.token

    async def deliver(self, row):
        # Fixed Apple hosts; the client cannot choose an arbitrary destination or topic.
        kind, prompt, deadline = row.get("kind") or "turn", row.get("prompt"), row.get("deadline") or 0
        silent = kind == "clear"
        headers = {"apns-topic": self.topic, "apns-push-type": "background" if silent else "alert",
                   "apns-priority": "5" if silent or kind in PASSIVE else "10", "apns-id": row["event"],
                   "apns-collapse-id": collapse_id(prompt) if prompt and not silent else row["event"],
                   "apns-expiration": str(int(deadline or row["created"] + MAX_AGE))}
        return await self._post(row["environment"], row["token"], headers, notification_payload(row))

    async def _post(self, environment, token, headers, payload):
        host = "api.sandbox.push.apple.com" if environment == "sandbox" else "api.push.apple.com"
        response = await self.client.post(f"https://{host}/3/device/{token}",
                                          headers={"authorization": "bearer " + self.bearer(), **headers}, json=payload)
        try:
            result = response.json() if response.content else {}
        except ValueError:
            result = {}
        if not isinstance(result, dict):
            result = {}
        if result.get("reason") == "ExpiredProviderToken":
            self.issued = 0
        return response.status_code, result.get("reason", ""), result.get("timestamp")

    async def deliver_live(self, row):
        """One Live Activity event (`row`: see Store.pending_live, plus `timestamp`). Same client and JWT as alerts."""
        end = row["event"] == "end"
        now = int(time.time())
        return await self._post(row["environment"], row["token"], {
            "apns-topic": self.topic + LIVE_TOPIC_SUFFIX, "apns-push-type": "liveactivity",
            "apns-priority": "10" if end else "5", "apns-id": str(uuid.uuid4()),
            "apns-expiration": str(now + (LIVE_END_TTL if end else LIVE_UPDATE_TTL))}, live_payload(row))

    async def deliver_background(self, device):
        """Silent push asking the app to refresh its widgets (no alert, no sound)."""
        return await self._post(device["environment"], device["token"], {
            "apns-topic": self.topic, "apns-push-type": "background", "apns-priority": "5", "apns-id": str(uuid.uuid4()),
            "apns-collapse-id": "hermes-widgets", "apns-expiration": str(int(time.time()) + 3600)}, widgets_payload())


async def deliver_live(store: Store, sender) -> dict:
    """One pass over the Live Activity queue. Timestamps are strictly increasing per activity (Apple drops older ones)."""
    import httpx
    counts = {"sent": 0, "other": 0}
    for row in await asyncio.to_thread(store.pending_live):
        row["timestamp"] = max(int(time.time()), int(row["last_ts"] or 0) + 1)
        try:
            status, reason, _ = await sender.deliver_live(row)
        except (httpx.HTTPError, OSError):
            status, reason = 0, "TransportError"
        await asyncio.to_thread(store.resolve_live, row, status, reason)
        counts["sent" if status == 200 else "other"] += 1
    return counts


async def deliver_widgets(store: Store, sender, minutes) -> dict:
    """Silent widget-refresh pushes, at most one per device every `minutes`; 0 disables. No retry before the next tick."""
    import httpx
    counts = {"sent": 0, "other": 0}
    if not minutes or minutes < 0:
        return counts
    for device in await asyncio.to_thread(store.claim_widget_pushes, minutes * 60):
        try:
            status, reason, timestamp = await sender.deliver_background(device)
        except (httpx.HTTPError, OSError):
            status, reason, timestamp = 0, "TransportError", None
        await asyncio.to_thread(store.resolve_device, device, status, reason, timestamp)
        counts["sent" if status == 200 else "other"] += 1
    return counts


async def deliver_pending(store: Store, sender: APNs) -> dict:
    """One worker pass. Presence is checked per row, immediately before the row would be sent."""
    import httpx
    counts = {"sent": 0, "suppressed": 0, "other": 0}
    for row in await asyncio.to_thread(store.pending):
        if await asyncio.to_thread(store.suppress_if_present, row):
            counts["suppressed"] += 1
            continue
        try:
            status, reason, timestamp = await sender.deliver(row)
        except (httpx.HTTPError, OSError):
            status, reason, timestamp = 0, "TransportError", None
        await asyncio.to_thread(store.resolve, row, status, reason, timestamp)
        counts["sent" if status == 200 else "other"] += 1
    return counts


async def deliver_all(store: Store, sender: APNs, minutes) -> None:
    """One pass. Alerts, Live Activity events and widget refreshes are independent: one failing kind must not
    starve the others."""
    for name, step in (("alerts", lambda: deliver_pending(store, sender)), ("live", lambda: deliver_live(store, sender)),
                       ("widgets", lambda: deliver_widgets(store, sender, minutes))):
        try:
            await step()
        except asyncio.CancelledError:
            raise
        except Exception as error:
            log.warning("Push worker step %s failed (%s)", name, type(error).__name__)
