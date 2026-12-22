#!/usr/bin/env python3
"""The notification plugin inside a real Hermes: which alerts a phone gets, what they carry, and what Apple could read.

Usage: fixture.sh start, then <Hermes python> scripts/gateway_fixture/check_push.py <fixture folder>
The fixture cannot reach Apple, so every alert stays in its outbox, where this script reads it."""
import asyncio
import base64
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import uuid

import httpx
import websockets

HOME = Path(sys.argv[1]).resolve() / "home"
BASE = "http://127.0.0.1:19333"
API = BASE + "/api/plugins/hermes-ios-push"
KEY = bytes(range(32))
HERE = Path(__file__).resolve().parent
assert (HOME / "ios-push/throwaway-key").is_file(), "Only for the disposable gateway fixture"
spec = importlib.util.spec_from_file_location("push", HOME / "plugins/hermes-ios-push/push_service.py")
push = importlib.util.module_from_spec(spec)
spec.loader.exec_module(push)
IDS = {"installation_id": str(uuid.uuid4()).upper(), "connection_id": str(uuid.uuid4()).upper()}


class Client:
    def __init__(self, http):
        self.http, self.events = http, []

    async def connect(self):
        ticket = (await self.http.post(BASE + "/api/auth/ws-ticket", json={})).json()["ticket"]
        self.ws = await websockets.connect(BASE.replace("http", "ws", 1) + "/api/ws?ticket=" + ticket, max_size=16 << 20)
        await self.rpc("client.capabilities", {"server_requests": True})
        return self

    async def read(self):
        frames = [json.loads(line) for line in (await asyncio.wait_for(self.ws.recv(), 90)).splitlines() if line.strip()]
        self.events += [f["params"] for f in frames if f.get("method") == "event"]
        return frames

    async def rpc(self, method, params):
        call = str(uuid.uuid4())
        await self.ws.send(json.dumps({"jsonrpc": "2.0", "id": call, "method": method, "params": params}))
        while True:
            for frame in await self.read():
                if frame.get("id") == call:
                    assert "error" not in frame, (method, frame["error"])
                    return frame["result"]

    async def event(self, kind, after=0):
        while True:
            found = next((e for e in self.events[after:] if e["type"] == kind), None)
            if found: return found
            await self.read()

    async def chat(self, profile="research"):
        chat = (await self.rpc("session.create", {"profile": profile}))["stored_session_id"]
        await self.rpc("session.resume", {"profile": profile, "session_id": chat})
        return chat

    async def send(self, chat, text, expected=True):
        submission, mark = str(uuid.uuid4()), len(self.events)
        if expected:
            saved = await self.http.put(API + "/expected", json={**IDS, "profile": "research", "session_id": chat, "submission_id": submission,
                                                                 "digest": push.text_digest(text)})
            saved.raise_for_status()
        await self.rpc("prompt.submit", {"profile": "research", "session_id": chat, "submission_id": submission, "text": text})
        return mark


def alerts(store, chat):
    with store.connect() as db:
        return [dict(r) for r in db.execute("SELECT * FROM outbox WHERE session=? AND connection=? ORDER BY rowid", (chat, IDS["connection_id"]))]


async def expect_alert(store, chat, kind, seconds=40):
    for _ in range(seconds * 2):
        found = [r for r in alerts(store, chat) if r["kind"] == kind]
        if found: return found[-1]
        await asyncio.sleep(0.5)
    raise AssertionError(f"no {kind} alert: {[(r['kind'], r['state'], r['reason']) for r in alerts(store, chat)]}")


def opened(row):
    """The alert as the phone reads it, after checking Apple can read none of it."""
    wire = push.notification_payload(row)
    text = json.dumps(wire, ensure_ascii=False, separators=(",", ":"))
    plain = push.decrypt_content(KEY, row["event"], wire["hermes"]["enc"])
    assert len(text.encode()) < 4096
    assert not any(str(v) in text for k, v in plain.items() if k in {"preview", "command"} and v), wire
    return wire, plain


async def main():
    store = push.Store(HOME / "ios-push")
    async with httpx.AsyncClient(timeout=60) as http:
        for method, path in (("GET", "/status"), ("PUT", "/devices"), ("PUT", "/expected"), ("PUT", "/presence"), ("PUT", "/activities"), ("POST", "/test")):
            assert (await http.request(method, API + path, json={})).status_code == 401, path
        (await http.post(BASE + "/auth/password-login", json={"provider": "basic", "username": "audit-user", "password": "audit-local-only"})).raise_for_status()
        status = (await http.get(API + "/status")).json()
        assert status["ready"] and {"prompts", "expected"} <= set(status["features"]), status
        device = {**IDS, "token": "ab" * 32, "environment": "sandbox", "key": base64.b64encode(KEY).decode(), "previews": True}
        (await http.put(API + "/devices", json=device)).raise_for_status()
        bad = await http.put(API + "/devices", json={**device, "key": "not-a-key"})
        assert bad.status_code == 422 and "not-a-key" not in bad.text
        print("PASS every route needs a sign-in, and refusals never repeat what was sent", flush=True)

        client = await Client(http).connect()
        chat = await client.chat()
        activity = {**IDS, "profile": "research", "session_id": chat, "activity_id": "ACT-CHECK", "token": "be" * 32, "environment": "sandbox",
                    "kind": "reply", "started_at": 1760000000.5}
        (await http.put(API + "/activities", json=activity)).raise_for_status()
        mark = await client.send(chat, "hello **there**")
        await client.event("message.complete", mark)
        wire, plain = opened(await expect_alert(store, chat, "turn"))
        assert wire["hermes"]["session_id"] == chat and wire["hermes"]["profile"] == "research" and wire["aps"]["mutable-content"] == 1
        assert plain["preview"].startswith("Fixture reply for: hello") and "*" not in plain["preview"], plain
        with store.connect() as db:
            live = [dict(r) for r in db.execute("SELECT * FROM live_queue WHERE activity='ACT-CHECK'")]
        assert live and live[-1]["event"] == "end" and json.loads(live[-1]["state"])["phase"] == "done", live
        assert "hello" not in live[-1]["state"]
        print("PASS a finished reply: one encrypted alert for that chat, and the Lock Screen card ends", flush=True)

        here = {**IDS, "profile": "research", "session_id": chat, "ttl": 60}
        (await http.put(API + "/presence", json=here)).raise_for_status()
        before = len(alerts(store, chat))
        mark = await client.send(chat, "I am looking at this chat")
        await client.event("message.complete", mark)
        await asyncio.sleep(6)
        shown = alerts(store, chat)[before:]
        assert all(r["state"] == "suppressed" for r in shown), shown
        (await http.request("DELETE", API + "/presence", json={k: v for k, v in here.items() if k != "ttl"})).raise_for_status()
        print("PASS no alert for a reply in the chat already on screen", flush=True)

        mark = await client.send(chat, "APPROVE this")
        asked = (await client.event("approval.request", mark))["payload"]
        row = await expect_alert(store, chat, "approval")
        wire, plain = opened(row)
        assert plain["prompt"] == asked["prompt_id"] and plain["command"] == "rm -rf ./fixture-disposable-folder", plain
        await client.rpc("approval.respond", {"profile": "research", "session_id": chat, "prompt_id": asked["prompt_id"],
                                              "execution_generation": asked["execution_generation"], "choice": "deny"})
        await client.event("message.complete", mark)
        await asyncio.sleep(2)
        left = next(r for r in alerts(store, chat) if r["event"] == row["event"])
        assert left["state"] != "pending" and not left["enc"], left
        print("PASS an approval: the exact command reaches the phone encrypted, and the alert is withdrawn once answered", flush=True)

        before = len(alerts(store, chat))
        mark = await client.send(chat, "SLOW20 stop me")
        await client.event("message.delta", mark)
        generation = [e for e in client.events[mark:] if e.get("execution_generation")][-1]["execution_generation"]
        await client.rpc("session.interrupt", {"profile": "research", "session_id": chat, "hold_queue": True, "execution_generation": generation})
        await asyncio.sleep(4)
        assert len(alerts(store, chat)) == before, alerts(store, chat)[before:]
        print("PASS a reply you stopped yourself stays silent", flush=True)

        bots = (await client.rpc("session.list", {"profile": "research", "title": "Bot Chat", "include_hidden": True}))["sessions"]
        if bots:
            bot = bots[0].get("resolved_id") or bots[0]["id"]
        else:
            made = await client.rpc("session.create", {"profile": "research", "title": "Bot Chat", "hidden": True, "follow_profile_config": True})
            bot = made["stored_session_id"]
            await client.rpc("session.title", {"profile": "research", "session_id": made["session_id"], "title": "Bot Chat"})
        name = "Push check " + str(uuid.uuid4())[:8]
        job = {"name": name, "prompt": "Say hello for an alert check.", "schedule": "0 8 * * *", "deliver": "bot-chat:research", "profile": "research"}
        (await http.post(BASE + "/api/cron/jobs", params={"profile": "research"}, json=job)).raise_for_status()
        jobs = (await http.get(BASE + "/api/cron/jobs", params={"profile": "research"})).json()
        job = next(j["id"] for j in (jobs["jobs"] if isinstance(jobs, dict) else jobs) if j["name"] == name)
        try:
            (await http.post(f"{BASE}/api/cron/jobs/{job}/trigger", params={"profile": "research"})).raise_for_status()
            wire, plain = opened(await expect_alert(store, bot, "turn", 150))
        finally:
            (await http.delete(f"{BASE}/api/cron/jobs/{job}", params={"profile": "research"})).raise_for_status()
        await asyncio.sleep(3)
        assert len([r for r in alerts(store, bot) if r["kind"] == "turn"]) == 1, alerts(store, bot)
        (HOME.parent / "cron-notification.apns").write_text(json.dumps(wire))
        print("PASS a routine that reports to a chat: exactly one alert, for that chat", flush=True)

        await client.send(chat, "SLOW40 keep going")
        await asyncio.sleep(3)
        await client.ws.close()
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(Path.home()), "HERMES_FIXTURE_DIR": str(HOME.parent)}
        await asyncio.to_thread(subprocess.run, [str(HERE / "fixture.sh"), "crash"], env=env, check=True, stdout=subprocess.DEVNULL)
        opened(await expect_alert(store, chat, "restarted", 60))
        print("PASS work lost in a crash is reported after the restart", flush=True)

        (await http.post(BASE + "/auth/password-login", json={"provider": "basic", "username": "audit-user", "password": "audit-local-only"})).raise_for_status()
        (await http.delete(f"{API}/devices/{IDS['installation_id']}/{IDS['connection_id']}")).raise_for_status()
        assert not [d for d in store.devices() if d["connection"] == IDS["connection_id"]] and not [r for r in alerts(store, chat) if r["enc"]]
        print("PASS turning alerts off forgets the phone, its key and everything waiting for it", flush=True)


if __name__ == "__main__":
    asyncio.run(main())
