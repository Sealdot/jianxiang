"""Track the one background instance started from this workspace."""

import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
from uuid import uuid4
from urllib.request import urlopen
from . import config


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["start", "stop", "status", "reset-test"])
    parser.add_argument("--lan", action="store_true")
    args = parser.parse_args()
    config.validate()
    root = config.DATA
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    state = root / "managed-service.json"
    prior = json.loads(state.read_text()) if state.exists() else {}

    def is_ours():
        if not prior:
            return False
        p = subprocess.run(
            ["ps", "-p", str(prior["pid"]), "-o", "lstart=,command="],
            capture_output=True,
            text=True,
        )
        return p.returncode == 0 and p.stdout.strip() == prior.get("process")

    if args.action == "reset-test":
        if (
            config.PROFILE != "test"
            or not (root / ".jianxiang-test").is_file()
            or is_ours()
        ):
            raise SystemExit("Only a stopped and marked test directory can be reset.")
        import fcntl

        with open(root / ".service.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            saved = root.with_name(root.name + "-preserved-" + uuid4().hex[:8])
            root.rename(saved)
        print("Test data retained at ", saved)
        return
    if args.action == "start":
        if is_ours():
            print("Already running", prior["pid"])
            return
        if config.PROFILE == "test":
            (root / ".jianxiang-test").touch()
        log = root / "service.log"
        fd = os.open(log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a") as out:
            proc = subprocess.Popen(
                [
                    sys.executable,
                    "-m",
                    "server.entry",
                    "start",
                    *(["--lan"] if args.lan else []),
                ],
                cwd=config.ROOT,
                stdout=out,
                stderr=out,
                start_new_session=True,
            )
        try:
            for _ in range(60):
                if proc.poll() is not None:
                    raise RuntimeError("Service exited. See " + str(log))
                try:
                    with urlopen("http://127.0.0.1:8765/readyz", timeout=0.5) as r:
                        if r.status == 200:
                            break
                except OSError:
                    time.sleep(0.15)
            else:
                raise RuntimeError("Startup timed out.")
            time.sleep(0.2)
            if proc.poll() is not None:
                raise RuntimeError("Port in use. Check the service log.")
            identity = subprocess.check_output(
                ["ps", "-p", str(proc.pid), "-o", "lstart=,command="], text=True
            ).strip()
            state.write_text(json.dumps({"pid": proc.pid, "process": identity}))
        except BaseException:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=20)
            raise
        print("Service started", proc.pid, "Log", log)
        return
    if args.action == "status":
        print(
            "Running " + str(prior["pid"]) if is_ours() else "No managed service in this directory."
        )
        return
    if is_ours():
        os.kill(prior["pid"], signal.SIGTERM)
        for _ in range(150):
            if not is_ours():
                break
            time.sleep(0.2)
        if is_ours():
            raise SystemExit("Service is still closing. Check the log.")
    state.unlink(missing_ok=True)
    print("Background service stopped.")
