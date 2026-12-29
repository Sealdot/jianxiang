"""Offline Mac capture, real Web readback, then an independent Apple library fetch."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from fixture import ROOT, Service


def exercise(verify_phone=None):
    with tempfile.TemporaryDirectory() as tmp, Service(Path(tmp)) as service:
        work = Path(tmp)
        app = work / "probe"
        shared = ("BookOCR", "LocalStore", "Sync", "NativeLibrary", "NativeLegacyView")
        mac = ("HotKey", "QuickEntry", "QuickFind", "LocalLibrary", "RecordDetail",
               "LinkIndex", "DouyinPage", "WeChatPage", "WeReadEngine", "WeReadService", "WeReadPanel")
        sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
        subprocess.run(["xcrun", "swiftc", "-D", "DEBUG", "-j", "1", "-swift-version", "5", "-parse-as-library",
                        "-I", f"{sdk}/usr/include/libxml2",
                        *(f"apple/Shared/{name}.swift" for name in shared),
                        *(f"apple/Mac/{name}.swift" for name in mac),
                        "tests/native43/RoundTrip.swift", "-o", app], check=True, cwd=ROOT)
        home = work / "home"
        home.mkdir()
        env = {k: v for k, v in os.environ.items() if not k.startswith("JX_")}
        env.update(CFFIXED_USER_HOME=str(home), JX_ACCEPT_CONTAINER=str(work / "mac"),
                   JX_ACCEPT_TOKEN=service.token, JX_ACCEPT_URL=service.base,
                   JX_ACCEPT_IDENTITY=json.dumps({k: service.ids[k] for k in ("libraryId", "serverInstanceId", "profile")}),
                   TEST_TEXT="Tidal lantern · 河口的灯塔")
        service.stop()
        result = subprocess.run([app, "offline"], env=env, capture_output=True, text=True, timeout=35)
        if result.returncode:
            raise RuntimeError(result.stderr[:500])
        env["TEST_ID"] = str(uuid.UUID(result.stdout.strip()))
        print("PASS Mac offline capture and retained queue", flush=True)
        service.start()
        assert service.ids["libraryId"] == json.loads(env["JX_ACCEPT_IDENTITY"])["libraryId"]
        subprocess.run([app, "sync"], env=env, check=True, timeout=35)
        print("PASS Reconnect to the same library and acknowledge once", flush=True)
        subprocess.run(["node", "tests/native43/web-read.cjs"], env=dict(env, TEST_KEY=service.owner),
                       cwd=ROOT, check=True, timeout=40)
        env.update(JX_ACCEPT_CONTAINER=str(work / "reader"), JX_ACCEPT_TOKEN=service.pair("Test reader")["token"])
        subprocess.run([app, "read"], env=env, check=True, timeout=35)
        print("PASS Independent Apple client fetches the same manifest, ID and text", flush=True)
        if verify_phone:
            verify_phone(service, env)
        assert len(service.api("GET", "/api/search")["items"]) == 1


if __name__ == "__main__":
    exercise()
