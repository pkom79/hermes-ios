#!/usr/bin/env python3
"""Fault-injecting HTTP and WebSocket proxy: app -> 19335 -> gateway on 19333.

Control it with GET http://127.0.0.1:19336/set?mode=<mode>&delay=<seconds>&cut=1
  pass               forward everything
  blackhole          nothing answers, sockets stay open
  refuse             HTTP 503, as while the gateway starts
  forbid             HTTP 403
  expire             HTTP 401
  dropack            forward the next prompt.submit, swallow its answer, then cut the socket
  dropsend           cut the socket before the next prompt.submit is forwarded
  noanswer:<method>  swallow every answer to that method
GET /calls returns the forwarded methods, for assertions.
GET /crash kills the gateway mid-run and returns once it answers again.
"""
import asyncio
import json
import os
import sys
import time

from aiohttp import ClientSession, ClientTimeout, WSMsgType, web

UPSTREAM = "http://127.0.0.1:19333"
STATE = {"mode": "pass", "delay": 0.0}
SOCKETS = set()
CALLS = []
LOG = open(sys.argv[1], "a", buffering=1)
REFUSALS = {"refuse": (503, "Gateway is warming up"), "forbid": (403, "Host not allowed"), "expire": (401, "Session expired")}


def note(kind, **fields):
    LOG.write(json.dumps({"t": round(time.time(), 3), "k": kind, **fields}) + "\n")


async def hang():
    while STATE["mode"] == "blackhole":
        await asyncio.sleep(0.2)


async def relay_socket(request):
    down = web.WebSocketResponse(max_msg_size=0)
    await down.prepare(request)
    SOCKETS.add(down)
    note("ws-open")
    names, swallowed = {}, set()
    async with request.app["session"].ws_connect(UPSTREAM + str(request.rel_url), max_msg_size=0) as up:

        async def client_to_server():
            async for message in down:
                if message.type != WSMsgType.TEXT:
                    continue
                await hang()
                frame = json.loads(message.data)
                method, params = frame.get("method"), frame.get("params") or {}
                names[frame.get("id")] = method
                CALLS.append({"method": method, "submission_id": params.get("submission_id"), "profile": params.get("profile"), "text": params.get("text")})
                note("call", method=method, submission_id=params.get("submission_id"))
                if STATE["delay"]:
                    await asyncio.sleep(STATE["delay"])
                if method == "prompt.submit" and STATE["mode"] == "dropsend":
                    STATE["mode"] = "pass"
                    note("cut-before-forward")
                    await down.close()
                    return
                if (method == "prompt.submit" and STATE["mode"] == "dropack") or STATE["mode"] == f"noanswer:{method}":
                    swallowed.add(frame["id"])
                await up.send_str(message.data)
            await up.close()

        async def server_to_client():
            async for message in up:
                if message.type != WSMsgType.TEXT:
                    continue
                await hang()
                if STATE["delay"]:
                    await asyncio.sleep(STATE["delay"] / 4)
                frames = [json.loads(line) for line in message.data.split("\n") if line.strip()]
                kept = [frame for frame in frames if frame.get("id") not in swallowed or frame.get("method")]
                for frame in frames:
                    if frame.get("id") in names and not frame.get("method"):
                        note("answer", method=names[frame["id"]], error=(frame.get("error") or {}).get("message"))
                if len(kept) < len(frames):
                    note("answer-swallowed")
                    if STATE["mode"] == "dropack":
                        STATE["mode"] = "pass"
                        await down.close()
                        return
                if swallowed and STATE["mode"] == "dropack":
                    continue
                if kept:
                    try:
                        await down.send_str("\n".join(json.dumps(frame) for frame in kept))
                    except Exception:
                        return

        tasks = [asyncio.create_task(client_to_server()), asyncio.create_task(server_to_client())]
        _, rest = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in rest:
            task.cancel()
    await down.close()
    SOCKETS.discard(down)
    note("ws-close")
    return down


async def handle(request):
    await hang()
    if STATE["mode"] in REFUSALS:
        status, detail = REFUSALS[STATE["mode"]]
        note(str(status), path=request.path)
        return web.json_response({"detail": detail}, status=status)
    if STATE["delay"]:
        await asyncio.sleep(STATE["delay"])
    if request.headers.get("Upgrade", "").lower() == "websocket":
        return await relay_socket(request)
    headers = {k: v for k, v in request.headers.items() if k.lower() not in ("host", "content-length", "accept-encoding")}
    async with request.app["session"].request(request.method, UPSTREAM + str(request.rel_url), data=await request.read(), headers=headers, allow_redirects=False) as answer:
        note("http", method=request.method, path=request.path, status=answer.status)
        out = web.Response(status=answer.status, body=await answer.read())
        for key, value in answer.headers.items():
            if key.lower() in ("content-type", "set-cookie", "location"):
                out.headers.add(key, value)
        return out


async def control(request):
    query = request.query
    if "mode" in query:
        STATE["mode"] = query["mode"]
    if "delay" in query:
        STATE["delay"] = float(query["delay"])
    if "clear" in query:
        CALLS.clear()
    if "cut" in query or query.get("mode") in REFUSALS:
        for socket in list(SOCKETS):
            await socket.close()
    note("control", **STATE)
    return web.json_response(STATE)


async def crash(request):
    note("crash")
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixture.sh")
    process = await asyncio.create_subprocess_exec("/bin/bash", script, "crash", stdin=asyncio.subprocess.DEVNULL,
                                                   stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
    return web.json_response({"exit": await process.wait()})


async def main():
    app = web.Application(client_max_size=2**28)
    app["session"] = ClientSession(timeout=ClientTimeout(total=None), auto_decompress=True)
    app.router.add_route("*", "/{path:.*}", handle)
    controls = web.Application()
    controls.router.add_get("/set", control)
    controls.router.add_get("/crash", crash)
    controls.router.add_get("/calls", lambda request: web.json_response(CALLS))
    for application, port in ((app, 19335), (controls, 19336)):
        runner = web.AppRunner(application, access_log=None)
        await runner.setup()
        await web.TCPSite(runner, "127.0.0.1", port).start()
    await asyncio.Event().wait()


asyncio.run(main())
