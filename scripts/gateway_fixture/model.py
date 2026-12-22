#!/usr/bin/env python3
"""Loopback model for the gateway fixture. Words in the newest user message choose the behaviour.

SLOW<n>   stream n words, one per second
SLOWTOOL  run a 25 second command, then answer
APPROVE   ask to run a command that needs approval
CLARIFY   ask a question with two choices
anything else streams a short reply
"""
import json
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = open(sys.argv[2], "a", buffering=1)


def text_of(content):
    if isinstance(content, str):
        return content
    return " ".join(part.get("text", "") for part in content or [] if isinstance(part, dict))


def tool_for(text):
    if "APPROVE" in text:
        return "terminal", {"command": "rm -rf ./fixture-disposable-folder"}
    if "CLARIFY" in text:
        return "clarify", {"question": "Which version should I use?", "choices": ["Short", "Detailed"]}
    if "SLOWTOOL" in text:
        return "terminal", {"command": "sleep 25; echo done"}
    return None


class Model(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *args):
        pass

    def reply_json(self, value):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(value).encode())

    def do_GET(self):
        self.reply_json({"object": "list", "data": [{"id": "gateway-fixture", "object": "model", "context_length": 200000}]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        messages = body.get("messages", [])
        text = next((text_of(m.get("content")) for m in reversed(messages) if m.get("role") == "user"), "")
        after_tool = bool(messages) and messages[-1].get("role") == "tool"
        LOG.write(json.dumps({"t": time.time(), "stream": bool(body.get("stream")), "user": text[-160:], "n": len(messages)}) + "\n")
        slow = re.search(r"SLOW(\d+)", text)
        count, delay = (int(slow.group(1)), 1.0) if slow else (24, 0.05)
        tool = None if after_tool else tool_for(text)
        call = tool and {"name": tool[0], "arguments": json.dumps(tool[1])}
        reply = "Fixture reply for: " + text[-60:] + ". " + " ".join(f"word{i}" for i in range(count)) + " END"
        if not body.get("stream"):
            message = {"role": "assistant", "content": reply}
            if call:
                message = {"role": "assistant", "content": None, "tool_calls": [{"id": "call_1", "type": "function", "function": call}]}
            self.reply_json({"id": "f", "object": "chat.completion", "created": int(time.time()), "model": "gateway-fixture",
                             "choices": [{"index": 0, "message": message, "finish_reason": "tool_calls" if call else "stop"}],
                             "usage": {"prompt_tokens": 10, "completion_tokens": 10, "total_tokens": 20}})
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def chunk(delta, finish=None):
            frame = {"id": "f", "object": "chat.completion.chunk", "created": int(time.time()), "model": "gateway-fixture",
                     "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            self.wfile.write(("data: " + json.dumps(frame) + "\n\n").encode())
            self.wfile.flush()

        try:
            if call:
                chunk({"role": "assistant", "tool_calls": [{"index": 0, "id": f"call_{time.time_ns()}", "type": "function", "function": call}]})
                chunk({}, "tool_calls")
            else:
                for word in reply.split(" "):
                    chunk({"content": word + " "})
                    time.sleep(delay)
                chunk({}, "stop")
            self.wfile.write(b"data: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError):
            pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Model).serve_forever()
