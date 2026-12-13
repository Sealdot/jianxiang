"""Isolated servers used by release validation. The public API is the only story writer."""

import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen
from urllib.error import HTTPError
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[1]
def uid():
    return str(uuid4())


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def until(call, timeout=15):
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        result = call()
        if result:
            return result
        time.sleep(0.15)
    raise AssertionError("Timed out waiting for service " + repr(call))


class Service:
    def __init__(self, run, data=None, **extra):
        self.run = run
        self.data = data or run / "data"
        self.port = port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.owner = secrets.token_urlsafe(32)
        self.token = None
        self.ids = {}
        self.proc = None
        self.env = {
            **{k: v for k,v in os.environ.items() if not k.startswith("JX_")},
            "JX_MODEL_PROVIDER": "off",
            "JX_PROFILE": "test",
            "JX_DATA": str(self.data),
            "JX_BACKUPS": str(run / "backups"),
            "JX_OWNER_KEY": self.owner,
            "JX_TEST_OPEN": "0",
            **extra,
        }

    def start(self):
        self.log = open(self.run / "service.log", "a")
        self.proc = subprocess.Popen(
            [sys.executable, "-m", "server.entry", "start", "--port", str(self.port)],
            env=self.env,
            cwd=ROOT,
            stdout=self.log,
            stderr=self.log,
        )

        def up():
            if self.proc.poll() is not None:
                raise RuntimeError((self.run / "service.log").read_text()[-2500:])
            try:
                return self.http("GET", "/readyz")[0] == 200
            except OSError:
                return False

        until(up, 15)
        self.token = self.pair("Test client")["token"]
        self.ids = self.api("GET", "/api/health")
        return self

    def stop(self):
        if self.proc:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
            self.proc = None
            self.log.close()

    def __enter__(self):
        try:
            return self.start()
        except BaseException:
            self.stop()
            raise

    def __exit__(self, *args):
        self.stop()

    def http(
        self, method, path, body=None, token=None, mime=None, headers=None, raw=False
    ):
        head = {} if token is None else {"Authorization": "Bearer " + token}
        if body is not None:
            if not isinstance(body, bytes):
                body = json.dumps(body, ensure_ascii=False).encode()
                mime = "application/json"
            head["Content-Type"] = mime or "application/octet-stream"
        req = Request(
            self.base + path,
            data=body,
            method=method,
            headers={**head, **(headers or {})},
        )
        try:
            response = urlopen(req, timeout=20)
        except HTTPError as exc:
            response = exc
        with response as r:
            data = r.read()
            return r.status, data if raw else json.loads(data)

    def pair(self, name):
        status, result = self.http(
            "POST", "/api/pair", {"key": self.owner, "name": name}
        )
        assert status == 200
        return result

    def api(self, method, path, body=None, status=200, **kw):
        code, value = self.http(method, path, body, token=self.token, **kw)
        assert code == status, (method, path, code, str(value)[:250])
        return value

    def create(self, kind, value, source="Web Capture", name="sample.png"):
        key = uid()
        q = {"kind": kind, "captured_at": now(), "source": source}
        body = None
        if kind == "link":
            q["url"] = value
        else:
            q["filename"] = name
            body = value if isinstance(value, bytes) else value.encode()
        return self.api(
            "PUT",
            "/api/captures/" + key + "?" + urlencode(q),
            body,
            mime="image/png" if kind == "image" else "text/plain",
        )

    def capture(self, raw, at=None, key=None, version=0):
        key, part = key or uid(), uid()
        query = urlencode({"kind":"text", "position":0})
        self.api("PUT", f"/api/items/{key}/parts/{part}?{query}", raw.encode(), mime="text/plain")
        data = {"operationId":uid(), "baseVersion":version, "source":"Web Capture",
                "manifest":[{"id":part, "kind":"text", "position":0, "text":raw}],
                "captured_at":at or now()}
        reply = self.api("POST", f"/api/items/{key}/commits", data)
        assert reply["id"] == key
        return key

    def thought(self, value, source="Web Note"):
        return self.api(
            "PUT",
            "/api/thoughts/" + uid(),
            {"text": value, "source": source, "captured_at": now()},
        )

    def op(self, kind, key, v, changes, op=None, status=200, resolves=None):
        return self.api(
            "POST",
            f"/api/items/{key}/operations" if kind == "items" else f"/api/items/{kind}/{key}/operations",
            {
                "operationId": op or uid(),
                "baseVersion": v,
                "changes": changes,
                "resolves": resolves,
            },
            status,
        )
