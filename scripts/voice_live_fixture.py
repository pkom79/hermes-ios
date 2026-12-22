"""Loopback-only WebRTC provider for the isolated, unmodified Hermes gateway.

No OpenAI account or microphone recording is used. The real iOS peer exchanges
SDP, audio tracks and data-channel messages with aiortc. Never deploy this module.
"""
import asyncio
import json
import threading

from aiortc import RTCPeerConnection, RTCSessionDescription, RTCConfiguration


# The dialect of a ChatGPT sign-in, with the event shapes of a real call (2026-12-22). It refuses `session.*` appends.
FRAMELESS_CHANNELS = {"speakable": "session.commentary.append", "commentary": "session.thinking.append"}
FRAMELESS_TRANSCRIPTS = {"session.input_transcript.delta": "input_transcript", "session.output_transcript.delta": "output_transcript"}


def from_frameless(event):
    kind = event["type"]
    if kind in {"session.context.append", "delegation.context.append"}:
        return {"type": FRAMELESS_CHANNELS[event["channel"]], "event_id": event["event_id"],
                "delegation_id": event.get("delegation_item_id"), "content": event["content"][0]["text"]}
    if kind in {"input_audio.pause", "input_audio.resume", "session.close"}:
        return event
    return None


def to_frameless(event):
    kind = event["type"]
    if kind in FRAMELESS_TRANSCRIPTS:
        name = FRAMELESS_TRANSCRIPTS[kind]
        return {"type": name + ".added", "start_ms": event["start_ms"], "end_ms": event["end_ms"],
                "item": {"id": "item", "type": name, "text": event["delta"]}}
    if kind == "session.delegation.created":
        return {"type": "delegation.created", "offset_ms": event["offset_ms"],
                "item": {"id": event["delegation"]["id"], "type": "delegation", "target": "client"}}
    if kind.endswith(".appended"):      # confirmed without naming the append
        return {"type": "session.context.appended", "start_ms": event["start_ms"], "end_ms": event["end_ms"]}
    return event


class LiveFixture:
    def __init__(self, frameless=False):
        self.frameless = frameless
        self.loop = asyncio.new_event_loop()
        self.peers = set()
        threading.Thread(target=self.loop.run_forever, daemon=True).start()

    def answer(self, body):
        return asyncio.run_coroutine_threadsafe(self._answer(body), self.loop).result(30)

    async def _answer(self, body):
        session = body["session"]
        assert session["model"] == "gpt-live-1"
        assert session["delegation"] == {"type": "client"}
        assert body["transport"]["sdp"].endswith("\r\n"), "SDP must retain CRLF"
        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.peers.add(peer)

        @peer.on("track")
        def track(track):
            async def drain():
                try:
                    while True:
                        await track.recv()
                except Exception:
                    pass
            asyncio.create_task(drain())

        @peer.on("datachannel")
        def channel_ready(channel):
            assert channel.label == "oai-events"
            def send(type, **fields):
                if channel.readyState == "open":
                    event = {"type": type, **fields}
                    channel.send(json.dumps(to_frameless(event) if self.frameless else event))

            @channel.on("message")
            def message(raw):
                event = json.loads(raw)
                if self.frameless:
                    refused = event["type"]
                    event = from_frameless(event)
                    if event is None:
                        print("LIVE FIXTURE refused " + refused, flush=True)
                        send("error", error={"type": "invalid_request_error", "code": "invalid_value", "message": "Invalid value: " + refused})
                        return
                kind = event["type"]
                print("LIVE FIXTURE received " + kind, flush=True)
                if kind in {"session.commentary.append", "session.thinking.append", "session.instructions.append"}:
                    # Delayed, correlated receipt: writing to the channel isn't delivery.
                    self.loop.call_later(.2, lambda: send(kind + "ed", client_event_id=event["event_id"], start_ms=2000, end_ms=3000))
                if kind == "session.commentary.append":
                    assert len(event["content"].encode()) <= 480
                    assert event["delegation_id"] == "fixture-first"
                    send("session.output_transcript.delta", delta=event["content"], start_ms=3000, end_ms=4000)
                elif kind == "session.close":
                    send("session.closed", reason="close_requested")
                    asyncio.create_task(peer.close())

            async def conversation():
                await asyncio.sleep(0.3)
                send("session.started", session={"id": "fixture-live"})
                await asyncio.sleep(1)
                send("session.input_transcript.delta", delta="Bonjour Hermes, résume ", start_ms=0, end_ms=500)
                send("session.input_transcript.delta", delta="mon projet en français.", start_ms=500, end_ms=1000)
                send("session.delegation.created", offset_ms=1000, delegation={"id": "fixture-first", "type": "client", "target": "hermes"})
                # Duplicate delivery must never submit the user's prompt twice.
                send("session.delegation.created", offset_ms=1000, delegation={"id": "fixture-first", "type": "client", "target": "hermes"})
            asyncio.create_task(conversation())

        @peer.on("connectionstatechange")
        async def changed():
            if peer.connectionState in {"failed", "closed"}:
                await peer.close()
                self.peers.discard(peer)

        await peer.setRemoteDescription(RTCSessionDescription(sdp=body["transport"]["sdp"], type="offer"))
        await peer.setLocalDescription(await peer.createAnswer())
        print("LIVE FIXTURE session voice=" + session["audio"]["output"]["voice"], flush=True)
        return {"session": {"id": "fixture-live"}, "transport": {"type": "webrtc", "sdp": peer.localDescription.sdp},
                **({"protocol": "frameless_bidi"} if self.frameless else {})}
