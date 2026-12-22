#!/usr/bin/env python3
"""A stand-in for RunPod's API, for rehearsing a whole session without renting anything.

    python3 tests/fake-runpod.py PORT SSH_PORT HOST_KEY_PUB LOG_FILE

It keeps pods in memory. A created pod goes PROVISIONING -> STARTING -> RUNNING over a few
polls, then reports SSH at 127.0.0.1:SSH_PORT. "exec" answers the two commands the tool uses.
Every request is appended to LOG_FILE so a test can check what was sent.
"""
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, SSH_PORT, HOST_KEY, LOG = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
pods = {}

def view(pod):
    polls = pod["polls"]
    status = pod["status"] or ("PROVISIONING" if polls < 1 else "STARTING" if polls < 2 else "RUNNING")
    direct = {"host": "127.0.0.1", "port": SSH_PORT, "username": "root", "command": ""} if status == "RUNNING" else None
    return {"id": pod["id"], "name": pod["name"], "status": status, "cost": 1.39,
            "createdAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(pod["created"])),
            "ssh": {"proxy": None, "direct": direct}, "runtime": None}

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass

    def reply(self, status, payload=None):
        data = b"" if payload is None else json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self, method):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length)) if length else None
        with open(LOG, "a") as log:
            log.write(json.dumps({"method": method, "path": self.path, "body": body}) + "\n")
        if self.headers.get("Authorization") != "Bearer test-key":
            return self.reply(401, {"title": "Unauthorized", "status": 401, "detail": "bad key"})
        path = self.path.split("?")[0].removeprefix("/v2")
        parts = [p for p in path.split("/") if p]
        if path == "/billing/balance":
            return self.reply(200, {"balanceAmount": 25.0, "billingMode": "PREPAID"})
        if path == "/catalog/gpus":
            dcs = [{"id": "EU-RO-1", "name": "EU Romania 1", "availability": "HIGH"}]
            return self.reply(200, {"gpus": [{"id": "NVIDIA GeForce RTX 5090", "name": "RTX 5090", "memory": 32,
                                               "price": {"secure": 1.39, "community": 0.99}, "minRam": 92,
                                               "availability": "HIGH", "dataCenters": dcs}]})
        if path == "/catalog/datacenters":
            return self.reply(200, {"dataCenters": [{"id": "EU-RO-1", "name": "EU Romania 1", "region": "EUROPE",
                                                     "networkVolumeTypes": ["STANDARD"],
                                                     "networkVolumePrice": {"standardPerGbMonth": 0.09}}]})
        if parts[:1] == ["pods"]:
            if len(parts) == 1 and method == "GET":
                return self.reply(200, {"pods": [view(p) for p in pods.values() if p["status"] != "TERMINATED"]})
            if len(parts) == 1 and method == "POST":
                pod = {"id": "pod_%d" % (len(pods) + 1), "name": body["name"], "status": None,
                       "polls": 0, "created": time.time(), "request": body}
                pods[pod["id"]] = pod
                return self.reply(201, view(pod))
            pod = pods.get(parts[1])
            if not pod or pod["status"] == "TERMINATED" and method != "GET":
                return self.reply(404, {"title": "Not Found", "status": 404, "detail": "pod not found"})
            if len(parts) == 2 and method == "GET":
                out = view(pod); pod["polls"] += 1
                return self.reply(200, out)
            if len(parts) == 2 and method == "DELETE":
                pod["status"] = "TERMINATED"
                return self.reply(204)
            if len(parts) == 3 and parts[2] == "exec":
                command = body["command"]
                out = HOST_KEY_TEXT if "ssh_host_ed25519_key.pub" in " ".join(command) else "12:00:00 bootstrap: fake log line\n"
                return self.reply(200, {"stdout": out, "stderr": "", "exitCode": 0, "timedOut": False,
                                        "truncated": False, "durationMs": 3})
        return self.reply(404, {"title": "Not Found", "status": 404, "detail": "no such route in the fake"})

    def do_GET(self): self.handle_any("GET")
    def do_POST(self): self.handle_any("POST")
    def do_DELETE(self): self.handle_any("DELETE")

HOST_KEY_TEXT = open(HOST_KEY).read()
ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
