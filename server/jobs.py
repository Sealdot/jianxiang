"""Durable work comes from SQLite. A restart resumes unfinished captures."""
import json
import logging
import os
import subprocess
import threading
import time
import urllib.error
import urllib.request
from urllib.parse import urljoin, urlsplit

from bs4 import BeautifulSoup

from .store import ROOT, db, original_path

LOG = logging.getLogger("uvicorn.error")
from .sources import extract

# Shared wake signal: capture saves set it via worker.wake, item commits and
# part OCR retries set it via notify — one event, no polling loop.
notify = threading.Event()


def recognize(digest, stop):
    runner = os.environ.get("JX_OCR", str(ROOT / ".build" / "jx-ocr"))
    failed = {"status": "failed", "text": "", "candidate": None}
    try:
        with subprocess.Popen([runner, str(original_path(digest))], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
            deadline = time.monotonic() + 120
            try:
                while not stop.is_set() and time.monotonic() < deadline:
                    try:
                        output, _ = proc.communicate(timeout=.5)
                        return json.loads(output) if proc.returncode == 0 else failed
                    except subprocess.TimeoutExpired:
                        continue
                return None if stop.is_set() else failed
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.communicate()
    except (OSError, ValueError, subprocess.SubprocessError):
        return failed


class Worker:
    def __init__(self):
        self.wake = notify
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True, name="capture-enrichment")

    def run(self):
        with db(write=True) as conn:
            for field in ("ocr_status","content_status"):
                conn.execute(f"UPDATE captures SET {field}='pending' WHERE {field}='processing'")
            conn.execute("UPDATE item_parts SET ocr_status='pending' WHERE ocr_status='processing'")
        while not self.stop.is_set():
            try:
                # Clear before checking SQLite so an enqueue during the check wakes the wait.
                self.wake.clear()
                if self.stop.is_set():
                    return
                item = part = None
                with db(write=True) as conn:
                    item = conn.execute("""SELECT * FROM captures WHERE ocr_status='pending'
                        OR content_status='pending' ORDER BY rowid LIMIT 1""").fetchone()
                    if item:
                        field="ocr_status" if item["kind"]=="image" else "content_status"
                        conn.execute(f"UPDATE captures SET {field}='processing' WHERE id=?",(item["id"],))
                    else:
                        part = conn.execute("""SELECT p.* FROM item_parts p JOIN items i ON i.id=p.item_id
                            WHERE p.ocr_status='pending' AND p.digest IS NOT NULL AND i.deleted=0
                            ORDER BY p.created_at LIMIT 1""").fetchone()
                        if part:
                            conn.execute("""UPDATE item_parts SET ocr_status='processing'
                                WHERE id=? AND version=? AND ocr_status='pending'""",
                                (part["id"], part["version"]))
                if not item and not part:
                    self.wake.wait()
                    continue
                if part:
                    result = recognize(part["digest"], self.stop)
                    if result is None:
                        return
                    with db(write=True) as conn:
                        conn.execute("""UPDATE item_parts SET ocr_status=?, ocr_text=?, candidate=?
                            WHERE id=? AND version=? AND ocr_status='processing'""",
                                     (result["status"], result["text"], result.get("candidate"),
                                      part["id"], part["version"]))
                        from . import timeline
                        timeline.refresh(conn, part["item_id"])
                elif item["kind"] == "image":
                    result = recognize(item["digest"], self.stop)
                    if result is None:
                        return
                    with db(write=True) as conn:
                        conn.execute("""UPDATE captures SET ocr_status=?, ocr_text=?, candidate=?
                            WHERE id=? AND process_version=? AND ocr_status='processing'""",
                                     (result["status"], result["text"], result.get("candidate"), item["id"],item["process_version"]))
                else:
                    original,state,reason=extract(item["url"])
                    with db(write=True) as conn:
                        conn.execute("""UPDATE captures SET original_text=COALESCE(?,original_text), content_status=CASE
                            WHEN ?='missing' AND EXISTS(SELECT 1 FROM materials WHERE capture_id=captures.id) THEN 'supplemented'
                            ELSE ? END,content_message=? WHERE id=? AND process_version=? AND content_status='processing'""",
                            (original,state,state,reason,item["id"],item["process_version"]))
            except Exception:
                LOG.exception("Background processing failed.")
                self.stop.wait(1)
