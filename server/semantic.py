"""Opt-in on-device sentence-similarity recall (`Search by meaning`).

This never replaces literal /api/search. It runs only when a user explicitly
asks: the allowed fields of the most recent N visible records (same filters as
the normal search) are embedded by the local Apple NLEmbedding runner and the
query vector is compared with sentence and word vectors — keyword overlap is not
consulted. The subprocess is bounded (candidate cap, wall-clock timeout,
concurrency semaphore) so an 8 GB Mac stays responsive.
"""

import json
import os
import subprocess
import threading
import time
from datetime import date, datetime
from pathlib import Path
from uuid import UUID

from fastapi import APIRouter, Query

from .items import current_parts
from .search import FIELDS, ITEM_FIELDS, PART_FIELDS, search_records
from .store import ROOT, db

router = APIRouter()

RUNNER = os.getenv("JX_SEMANTIC", str(ROOT / ".build" / "jx-semantic"))
TIMEOUT = float(os.getenv("JX_SEMANTIC_TIMEOUT", "20"))
DEFAULT_RECORDS = int(os.getenv("JX_SEMANTIC_RECORDS", "240"))
MAX_RECORDS = 400
MAX_FIELDS = int(os.getenv("JX_SEMANTIC_FIELDS", "1200"))
FIELD_LIMIT = 1200  # characters kept per candidate text
PER_RECORD_FIELDS = 8
# Scores combine real local word and sentence vectors. A low floor keeps weak
# but genuine neighbors visible; nothing is boosted or fabricated.
MIN_SCORE = float(os.getenv("JX_SEMANTIC_MIN_SCORE", "0.3"))

_slots = threading.BoundedSemaphore(2)

def record_fields(conn, hit):
    """Resolve each eligible snippet to the particular original that contains it."""
    kind, key = hit["kind"], hit["id"]
    if kind == "items":
        fields = conn.execute("SELECT clue,tags,source,category,note FROM items WHERE id=?", (key,)).fetchone()
        parts = current_parts(conn, key)
        for part in parts:
            origin = ("/api/files/" + part["digest"] if part["digest"]
                      else f"/api/items/{key}/versions/{part['version']}")
            for label, column in PART_FIELDS:
                yield label, part[column], origin, part["id"], None, part["digest"]
        for label, column in ITEM_FIELDS:
            yield label, fields[column], hit["original_url"], None, None, None
        return
    columns = ",".join(column for _, column in FIELDS[kind])
    row = conn.execute(f"SELECT {columns} FROM {kind} WHERE id=?", (key,)).fetchone()
    for label, column in FIELDS[kind]:
        yield label, row[column], hit["original_url"], None, None, hit["digest"]
    if kind == "captures":
        for m in conn.execute("SELECT id,text,filename,digest FROM materials WHERE capture_id=? ORDER BY created_at,id", (key,)):
            origin = ("/api/files/" + m["digest"] if m["digest"]
                      else f"/api/captures/{key}/materials/{m['id']}")
            for label, column in (("Additional material", "text"), ("Original filename", "filename")):
                yield label, m[column], origin, None, m["id"], m["digest"]


def collect(conn, type_, source, since, until, topic, favorite, limit, field_cap, from_instant, before):
    page = search_records(conn, "", type_, source, since, until, topic, favorite, limit,
                          from_instant=from_instant, before=before)
    candidates = []
    capped = page["more"]
    records = 0
    for hit in page["items"]:
        if len(candidates) >= field_cap:
            capped = True
            break
        records += 1
        added = 0
        for field, text, url, part, material, digest in record_fields(conn, hit):
            value = str(text or "").strip()
            if not value:
                continue
            if added == PER_RECORD_FIELDS or len(candidates) == field_cap:
                capped = True
                break
            candidates.append({**hit, "key": str(len(candidates)), "field": field,
                               "text": value[:FIELD_LIMIT], "part_id": part, "material_id": material,
                               "original_url": url, "digest": digest})
            added += 1
    return candidates, records, capped


@router.get("/api/semantic")
def semantic(
    q: str = Query(..., min_length=1, max_length=250),
    type: str = "",
    source: str = "",
    since: date | None = None,
    until: date | None = None,
    from_instant: datetime | None = None,
    before: datetime | None = None,
    topic: UUID | None = None,
    favorite: bool = False,
    limit: int = Query(30, ge=1, le=80),
    n: int = Query(DEFAULT_RECORDS, ge=1, le=MAX_RECORDS),
):
    runner = Path(os.getenv("JX_SEMANTIC", RUNNER))
    scope = {"records": 0, "fields": 0, "limit": limit, "n": n,
             "model": None, "elapsed_ms": None, "capped": False, "embedded": 0, "skipped_other_language": 0,
             "min_score": MIN_SCORE}
    if not runner.is_file() or not os.access(runner, os.X_OK):
        return {"status": "unavailable", "reason": "semantic_tool_missing",
                "items": [], "scope": scope}
    if not _slots.acquire(blocking=False):
        return {"status": "busy", "reason": "concurrent_semantic_queries",
                "items": [], "scope": scope}
    try:
        started = time.monotonic()
        with db() as conn:
            candidates, records, capped = collect(
                conn, type or None, source or None, since, until,
                str(topic) if topic else None, favorite, n, MAX_FIELDS, from_instant, before)
        scope.update(records=records, fields=len(candidates), capped=capped)
        if not candidates:
            return {"status": "ok", "items": [], "scope": scope}
        job = json.dumps({
            "query": q.strip(),
            "candidates": [{"key": c["key"], "text": c["text"]} for c in candidates],
        }, ensure_ascii=False)
        try:
            proc = subprocess.run(
                [str(runner)], input=job.encode(), capture_output=True,
                timeout=TIMEOUT, check=False)
        except subprocess.TimeoutExpired:
            return {"status": "timeout", "reason": "semantic_timeout",
                    "items": [], "scope": scope}
        scope["elapsed_ms"] = round((time.monotonic() - started) * 1000)
        try:
            reply = json.loads(proc.stdout or b"{}")
        except ValueError:
            return {"status": "error", "reason": "semantic_bad_output",
                    "items": [], "scope": scope}
        if reply.get("status") != "ok":
            return {"status": "unavailable",
                    "reason": "model_unavailable",
                    "items": [], "scope": scope}
        scope["model"] = reply.get("model")
        scope["embedded"] = reply.get("embedded", 0)
        scope["skipped_other_language"] = reply.get("skipped_other_language", 0)
        scores = {entry["key"]: entry["score"] for entry in reply.get("results", [])}
        by_key = {c["key"]: c for c in candidates}
        hits = []
        for key, score in scores.items():
            if score < MIN_SCORE or key not in by_key:
                continue
            c = by_key[key]
            hits.append({
                "id": c["id"], "kind": c["kind"],
                "type": c["type"],
                "title": c["title"] or "Item", "at": c["at"],
                "source": c["source"], "field": c["field"],
                "snippet": c["text"][:180], "version": c["version"],
                "score": round(score, 4),
                "part_id": c["part_id"], "material_id": c["material_id"],
                "digest": c["digest"], "original_url": c["original_url"],
            })
        hits.sort(key=lambda h: h["score"], reverse=True)
        unique = {}
        for hit in hits:
            unique.setdefault((hit["kind"], hit["id"]), hit)
        return {"status": "ok", "items": list(unique.values())[:limit], "scope": scope}
    finally:
        _slots.release()
