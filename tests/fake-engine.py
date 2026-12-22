#!/usr/bin/env python3
"""A stand-in for the model server, so `oq smoke` and `oq ctxtest` can be tried without a GPU.

It speaks just enough of the OpenAI chat API: /v1/models, and /v1/chat/completions with and
without streaming. It "recalls" secret codes by finding them in the prompt, calls a tool when
one is offered, and reports prompt tokens as characters / 4.

    python3 tests/fake-engine.py 8099 &
    OQ_ENGINE_URL=http://127.0.0.1:8099 OQ_ENGINE_KEY=fake oq smoke
"""
import json, re, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = "fake"

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass

    def reply(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorised(self):
        if self.headers.get("Authorization") == "Bearer " + KEY:
            return True
        self.reply(401, {"error": "bad key"})
        return False

    def do_GET(self):
        if not self.authorised(): return
        if self.path == "/v1/models":
            self.reply(200, {"object": "list", "data": [{"id": "fake-qwen4", "object": "model"}]})
        else:
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        if not self.authorised(): return
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        text = "\n".join(m["content"] for m in body["messages"] if isinstance(m.get("content"), str))
        last = body["messages"][-1]["content"]
        prompt_tokens = len(text) // 4
        codes = re.findall(r"secret code for (.+?) is (\d{6})", text)
        tool = None
        if body.get("tools"):
            tool = {"index": 0, "id": "call_1", "type": "function",
                    "function": {"name": body["tools"][0]["function"]["name"], "arguments": "{\"city\": \"Dublin\"}"}}
            answer = ""
        elif "middle vault" in last and "only the code" in last:
            answer = dict(codes).get("the middle vault", "unknown")
        elif codes:
            answer = " ".join(f"{name}={code}" for name, (_, code) in zip(["first", "middle", "last"], codes))
        else:
            answer = "A pipe connects the output of one program to the input of the next. " * 6
        words = answer.split(" ")
        usage = {"prompt_tokens": prompt_tokens, "completion_tokens": max(1, len(words)), "total_tokens": prompt_tokens + len(words)}
        if not body.get("stream"):
            self.reply(200, {"choices": [{"index": 0, "message": {"role": "assistant", "content": answer}}], "usage": usage})
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        def send(obj):
            data = ("data: " + (obj if isinstance(obj, str) else json.dumps(obj)) + "\n\n").encode()
            self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.flush()
        time.sleep(0.2)                      # stands in for reading the prompt
        if tool:
            send({"choices": [{"index": 0, "delta": {"tool_calls": [tool]}}]})
        for i, word in enumerate(words):
            if not answer: break
            send({"choices": [{"index": 0, "delta": {"content": word + (" " if i < len(words) - 1 else "")}}]})
            time.sleep(0.01)
        send({"choices": [], "usage": usage})
        send("[DONE]")
        self.wfile.write(b"0\r\n\r\n")

if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8099
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
