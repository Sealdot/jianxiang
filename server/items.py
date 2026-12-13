"""Unified capture items: staged parts, atomic manifest commit, versioned resubmit.

One item keeps a stable ID across text, link, image and PDF parts uploaded in the
same session. Parts stage byte-by-byte; only a commit that verifies every listed
original publishes a version. The operations table makes commit retries return the
stored result while a reused operation ID carrying different content is rejected.
"""

import json
import logging
from datetime import datetime, timezone
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, HTTPException, Query, Request
from fastapi.responses import FileResponse, JSONResponse, PlainTextResponse
from pydantic import BaseModel, Field

from .content import pack, signature, stamp, validate_url, visible
from .jobs import notify
from . import timeline
from .organize import Mutation, apply_mutation, normalized
from .schema import identity
from .sources import extract
from .store import (
    IMAGE_TYPES, VIDEO_TYPES, StorageLayoutError, db, original_path,
    read_original, required, rows, save_file, stream_digest,
)

router = APIRouter()

PART_KINDS = ("text", "link", "image", "pdf", "file")
FILE_MIMES = {
    "image": IMAGE_TYPES,
    "pdf": {"application/pdf"},
    "file": None,  # Store arbitrary user-selected attachments and download them as files.
}
PART_FILE_LIMIT = 100 * 1024 * 1024
TEXT_LIMIT = 200000


def iso(value: datetime):
    if value.tzinfo is None:
        raise HTTPException(422, "Include a time zone.")
    return value.astimezone(timezone.utc).isoformat()


class CommitPart(BaseModel):
    id: UUID
    kind: Literal["text", "link", "image", "pdf", "file"]
    position: int = Field(ge=0)
    text: str | None = Field(default=None, max_length=TEXT_LIMIT)
    url: str | None = Field(default=None, max_length=8192)
    digest: str | None = Field(default=None, pattern="^[a-f0-9]{64}$")
    filename: str | None = Field(default=None, max_length=255)


class Commit(BaseModel):
    operationId: UUID
    baseVersion: int = Field(ge=0)
    source: str = Field(min_length=1, max_length=100)
    captured_at: datetime
    clue: str | None = Field(default=None, max_length=2000)
    tags: list[str] | None = Field(default=None, max_length=60)
    favorite: bool | None = None
    manifest: list[CommitPart] = Field(min_length=1, max_length=40)


def normalize(part):
    text = (part.text or "").strip() or None
    if part.kind == "text":
        if not text or len(part.text) > TEXT_LIMIT:
            raise HTTPException(422, "Text parts cannot be empty.")
        if part.url or part.digest:
            raise HTTPException(422, "Text parts cannot include a file or URL.")
        return {"id": str(part.id), "kind": "text", "position": part.position,
                "text": part.text, "url": None, "digest": None, "filename": None}
    if part.kind == "link":
        validate_url(part.url)
        if part.text or part.digest:
            raise HTTPException(422, "Link parts store only the original URL.")
        return {"id": str(part.id), "kind": "link", "position": part.position,
                "text": None, "url": part.url, "digest": None,
                "filename": part.filename}
    if not part.digest:
        raise HTTPException(422, "File parts require a digest.")
    if part.text or part.url:
        raise HTTPException(422, "File parts cannot include text or links.")
    return {"id": str(part.id), "kind": part.kind, "position": part.position,
            "text": None, "url": None, "digest": part.digest, "filename": part.filename}


def manifest_hash(parts):
    return signature([{k: p[k] for k in ("id", "kind", "position", "text", "url", "digest", "filename")}
                      for p in sorted(parts, key=lambda p: (p["position"], p["id"]))])


def receipt_fields(conn, key=None, op=None):
    ids = identity(conn)
    reply = {"libraryId": ids.get("libraryId"),
             "serverInstanceId": ids.get("serverInstanceId")}
    if key is not None:
        reply["item"] = key
    if op is not None:
        reply["operationId"] = op
    return reply


def ocr_ready(kind, mime, digest):
    return bool(digest) and (kind == "image" or (kind == "file" and mime in IMAGE_TYPES))


def staged_match(row, kind, position, text, url, digest, filename):
    return (row["kind"], row["position"], row["text"], row["url"], row["digest"], row["filename"]) == (
        kind, position, text, url, digest, filename)


@router.put("/api/items/{item_id}/parts/{part_id}")
async def stage_part(item_id: UUID, part_id: UUID, request: Request,
                     kind: Literal["text", "link", "image", "pdf", "file"],
                     position: int = Query(0, ge=0),
                     url: str | None = Query(None, max_length=8192),
                     filename: str | None = Query(None, max_length=255)):
    text, digest, mime, size = None, None, None, None
    if kind == "link":
        validate_url(url)
    elif kind == "text":
        raw = bytearray()
        async for chunk in request.stream():
            raw.extend(chunk)
            if len(raw) > TEXT_LIMIT:
                raise HTTPException(413, "Text part too long.")
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            raise HTTPException(422, "Use UTF-8 text.")
        if not text.strip():
            raise HTTPException(422, "Empty text part.")
        mime = "text/plain"
        size = len(raw)
    else:
        file = await save_file(request, FILE_MIMES[kind], limit=PART_FILE_LIMIT)
        digest, mime, size = file
    with db(write=True) as conn:
        existing = conn.execute(
            "SELECT * FROM item_staging WHERE item_id=? AND part_id=?",
            (str(item_id), str(part_id)),
        ).fetchone()
        if existing:
            if not staged_match(existing, kind, position, text, url, digest, filename):
                return JSONResponse(
                    {"detail": "Different content is already staged for this part. Commit or clear it first.",
                     "staged": dict(existing), "item_id": str(item_id)},
                    status_code=409,
                )
            return dict(existing, id=str(part_id))
        conn.execute(
            """INSERT INTO item_staging(item_id,part_id,kind,position,text,url,digest,filename,mime,size,created_at)
               VALUES(?,?,?,?,?,?,?,?,?,?,?)""",
            (str(item_id), str(part_id), kind, position, text, url, digest, filename, mime, size, stamp()),
        )
        return dict(conn.execute(
            "SELECT * FROM item_staging WHERE item_id=? AND part_id=?",
            (str(item_id), str(part_id)),
        ).fetchone(), id=str(part_id))


@router.get("/api/items/{item_id}/staging")
def staging(item_id: UUID):
    with db() as conn:
        return {"item_id": str(item_id),
                "parts": rows(conn, "SELECT * FROM item_staging WHERE item_id=? ORDER BY position,part_id",
                              (str(item_id),))}


@router.post("/api/items/{item_id}/commits")
def commit(item_id: UUID, body: Commit):
    op = str(body.operationId)
    key = str(item_id)
    intent = body.model_dump(mode="json")
    if body.clue is None:
        # Keep the request hash of every operation created before initial clues were supported.
        intent.pop("clue", None)
    if body.tags is None:
        intent.pop("tags", None)
    if body.favorite is None:
        intent.pop("favorite", None)
    fingerprint = signature(["item-commit", key, intent])
    parts = [normalize(part) for part in body.manifest]
    if len({p["id"] for p in parts}) != len(parts):
        raise HTTPException(422, "Duplicate part ID.")
    if len({p["position"] for p in parts}) != len(parts):
        raise HTTPException(422, "Duplicate position.")
    parts = sorted(parts, key=lambda p: p["position"])
    wanted = manifest_hash(parts)
    queued_ocr = False
    auto_queued = False
    with db(write=True) as conn:
        old = conn.execute("SELECT * FROM operations WHERE id=?", (op,)).fetchone()
        if old:
            if old["request_hash"] != fingerprint:
                raise HTTPException(409, "This operation ID was used for another change.")
            reply = json.loads(old["result"])
            # The stored result stays verbatim; older receipts gain the
            # verifiable scope fields they predate.
            reply.update(receipt_fields(conn, key, op))
            return JSONResponse(reply, status_code=409 if "conflict" in reply else 200)
        provenance = receipt_fields(conn, key, op)
        tags = normalized(conn,"items",{"tags":body.tags})["tags"] if body.tags is not None else "[]"
        existing = conn.execute("SELECT * FROM items WHERE id=?", (key,)).fetchone()
        reply = None
        if existing and existing["manifest_hash"] == wanted:
            # captured_at may legitimately be regenerated by clients on re-save;
            # a different source or a removed record is a real conflict instead.
            if existing["deleted"]:
                reply = {"detail": "Record deleted. Restore it or save a copy.", "conflict": op,
                         "version": existing["version"], "deleted": True,
                         "manifest_hash": existing["manifest_hash"], **provenance}
            elif existing["source"] == body.source:
                reply = {"id": key, "version": existing["version"], "manifest_hash": wanted,
                         "unchanged": True, **provenance}
            else:
                reply = {"detail": "The manifest matches but the source differs. Check the original submission.",
                         "conflict": op, "version": existing["version"],
                         "manifest_hash": existing["manifest_hash"], **provenance}
        elif not existing and body.baseVersion > 0:
            reply = {"detail": "Record not found at this version.", "conflict": op,
                     "version": 0, **provenance}
        elif existing and body.baseVersion == 0:
            reply = {"detail": "A different record already uses this ID.", "conflict": op,
                     "version": existing["version"], "manifest_hash": existing["manifest_hash"],
                     "existing_manifest": existing["manifest_hash"], **provenance}
        elif existing and existing["version"] != body.baseVersion:
            reply = {"detail": "The record changed. Reload it.", "conflict": op,
                     "version": existing["version"],
                     "manifest_hash": existing["manifest_hash"], **provenance}
        if reply is None:
            version = 1 if not existing else existing["version"] + 1
            staged = {r["part_id"]: r for r in rows(
                conn, "SELECT * FROM item_staging WHERE item_id=?", (key,))}
            known = {r["digest"]: dict(r) for r in conn.execute(
                "SELECT digest,mime,size FROM files").fetchall()}
            missing = []
            held_by = {}
            for part in parts:
                if not part["digest"]:
                    continue
                entry = staged.get(part["id"])
                held = entry if entry and entry["digest"] == part["digest"] else known.get(part["digest"])
                if not held:
                    missing.append({"id": part["id"], "filename": part["filename"],
                                    "digest": part["digest"], "reason": "Upload the original first."})
                    continue
                try:
                    with read_original(part["digest"]) as src:
                        if stream_digest(src) != part["digest"]:
                            raise StorageLayoutError("digest mismatch")
                except (StorageLayoutError, OSError):
                    missing.append({"id": part["id"], "filename": part["filename"],
                                    "digest": part["digest"], "reason": "Original missing or checksum mismatch. Select it again."})
                    continue
                held_by[part["id"]] = held
            if missing:
                return JSONResponse({"detail": "Some originals are missing. Keep the local draft until the manifest is committed.",
                                     "missing": missing, **receipt_fields(conn, key, op)},
                                    status_code=422)
            for part in parts:
                if part["digest"] and part["digest"] not in known:
                    entry = held_by[part["id"]]
                    conn.execute("INSERT OR IGNORE INTO files VALUES(?,?,?)",
                                 (part["digest"], entry["mime"], entry["size"]))
            if existing:
                conn.execute("UPDATE items SET version=?,manifest_hash=? WHERE id=?",
                             (version, wanted, key))
            else:
                conn.execute(
                    "INSERT INTO items(id,source,captured_at,created_at,manifest_hash,version,clue,tags) VALUES(?,?,?,?,?,1,?,?)",
                    (key, body.source, iso(body.captured_at), stamp(), wanted,body.clue or "",tags))
                if body.favorite:
                    conn.execute("INSERT OR IGNORE INTO favorites(kind,entity) VALUES('items',?)",(key,))
            prior_ocr = {r["digest"]: r for r in conn.execute(
                "SELECT digest,ocr_text,candidate FROM item_parts "
                "WHERE item_id=? AND ocr_status='done' AND digest IS NOT NULL", (key,)).fetchall()}
            for part in parts:
                entry = held_by.get(part["id"], {})
                mime = entry.get("mime") or ("text/plain" if part["kind"] == "text" else None)
                prior = prior_ocr.get(part["digest"])
                if prior:
                    ocr_status, ocr_text, candidate = "done", prior["ocr_text"], prior["candidate"]
                elif ocr_ready(part["kind"], mime, part["digest"]):
                    ocr_status, ocr_text, candidate = "pending", None, None
                    queued_ocr = True
                else:
                    ocr_status, ocr_text, candidate = "not_applicable", None, None
                conn.execute(
                    """INSERT INTO item_parts(id,item_id,version,position,kind,text,url,digest,filename,mime,size,
                       ocr_status,ocr_text,candidate,created_at)
                       VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (part["id"], key, version, part["position"], part["kind"], part["text"], part["url"],
                     part["digest"], part["filename"], mime,
                     entry.get("size") or (len(part["text"].encode()) if part["text"] else None),
                     ocr_status, ocr_text, candidate, stamp()))
            conn.execute("INSERT INTO item_versions VALUES(?,?,?,?,?)",
                         (key, version, pack(parts), op, stamp()))
            timeline.refresh(conn, key)
            conn.execute("DELETE FROM item_staging WHERE item_id=? AND part_id IN (%s)"
                         % ",".join("?" * len(parts)), (key, *[p["id"] for p in parts]))
            reply = {"id": key, "version": version, "manifest_hash": wanted,
                     "parts": parts, "operationId": op, "committed_at": stamp(),
                     **provenance}
            conn.execute("SAVEPOINT capture_auto_archive")
            try:
                from . import auto_archive
                auto_queued = auto_archive.on_item_committed(conn, key, version)
            except Exception:
                conn.execute("ROLLBACK TO capture_auto_archive")
                logging.getLogger("uvicorn.error").exception("Could not schedule archiving. Your record was saved.")
            finally:
                conn.execute("RELEASE capture_auto_archive")
        if body.favorite is not None and "conflict" not in reply:
            reply["saved_favorite"] = conn.execute(
                "SELECT 1 FROM favorites WHERE kind='items' AND entity=?", (key,)).fetchone() is not None
        if body.clue is not None and "conflict" not in reply:
            reply["saved_clue"] = conn.execute("SELECT clue FROM items WHERE id=?",(key,)).fetchone()[0]
        if body.tags is not None and "conflict" not in reply:
            reply["saved_tags"] = json.loads(conn.execute("SELECT tags FROM items WHERE id=?",(key,)).fetchone()[0])
        conn.execute("INSERT INTO operations VALUES(?,?,?,?,?,?)",
                     (op, "items", key, fingerprint, pack(reply), stamp()))
    if queued_ocr:
        notify.set()
    if auto_queued:
        # Wake after the commit so the worker can actually claim the new op.
        from . import knowledge as _knowledge
        _knowledge.worker.wake.set()
    return JSONResponse(reply, status_code=409 if "conflict" in reply else 200)


@router.post("/api/items/{item_id}/operations")
def mutate(item_id: UUID, body: Mutation):
    return apply_mutation("items", str(item_id), body)


def committed_version(conn, key):
    row = conn.execute(
        "SELECT MAX(version) FROM item_versions WHERE item_id=?", (key,)).fetchone()
    return row[0]


def current_parts(conn, key):
    return rows(
        conn,
        "SELECT * FROM item_parts WHERE item_id=? AND version=? ORDER BY position",
        (key, committed_version(conn, key)),
    )


@router.get("/api/items/{item_id}")
def detail(item_id: UUID):
    with db() as conn:
        item = visible(conn, "items", item_id)
        return dict(item, timeline=timeline.metadata(conn, str(item_id)),
                    parts=current_parts(conn, str(item_id)),
                    versions=[r["version"] for r in conn.execute(
                        "SELECT version FROM item_versions WHERE item_id=? ORDER BY version",
                        (str(item_id),))])


@router.get("/api/items")
def listing():
    with db() as conn:
        return [dict(item, parts=current_parts(conn, item["id"]))
                for item in rows(conn, "SELECT * FROM items WHERE deleted=0 ORDER BY captured_at DESC LIMIT 500")]


@router.get("/api/items/{item_id}/versions/{version}")
def version_manifest(item_id: UUID, version: int, read_part: UUID | None = None):
    with db() as conn:
        required(conn, "items", item_id)
        row = conn.execute(
            "SELECT * FROM item_versions WHERE item_id=? AND version=?",
            (str(item_id), version)).fetchone()
        if row is None:
            raise HTTPException(404, "Version not found.")
        manifest = json.loads(row["manifest"])
        if read_part:
            part = next((p for p in manifest if p["id"] == str(read_part)), None)
            if not part or part["kind"] not in ("text","link"):
                raise HTTPException(404, "Text not found in this version.")
            return PlainTextResponse(part["text"] if part["kind"] == "text" else part["url"])
        return dict(row, manifest=manifest)


@router.post("/api/items/{item_id}/parts/{part_id}/fetch")
def fetch_part(item_id: UUID, part_id: UUID):
    with db(write=True) as conn:
        item = visible(conn, "items", item_id)
        version = committed_version(conn, str(item_id))
        part = conn.execute(
            "SELECT * FROM item_parts WHERE id=? AND item_id=? AND version=?",
            (str(part_id), str(item_id), version)).fetchone()
        if part is None:
            raise HTTPException(404, "Part not found in this version.")
        if part["kind"] != "link":
            raise HTTPException(422, "Only links can fetch page content.")
        text, state, reason = extract(part["url"])
        conn.execute(
            "UPDATE item_parts SET fetch_status=?,fetch_text=COALESCE(?,fetch_text),fetch_message=? WHERE id=? AND item_id=? AND version=?",
            (state, text, reason, str(part_id), str(item_id), version))
        return dict(conn.execute(
            "SELECT * FROM item_parts WHERE id=? AND version=?",
            (str(part_id), version)).fetchone())


@router.post("/api/items/{item_id}/parts/{part_id}/processing/{action}")
def part_processing(item_id: UUID, part_id: UUID, action: Literal["retry", "cancel"]):
    with db(write=True) as conn:
        visible(conn, "items", item_id)
        version = committed_version(conn, str(item_id))
        part = conn.execute(
            "SELECT * FROM item_parts WHERE id=? AND item_id=? AND version=?",
            (str(part_id), str(item_id), version)).fetchone()
        if part is None:
            raise HTTPException(404, "Part not found in this version.")
        if not ocr_ready(part["kind"], part["mime"], part["digest"]):
            raise HTTPException(422, "This part does not require text recognition.")
        state = "pending" if action == "retry" else "cancelled"
        conn.execute(
            "UPDATE item_parts SET ocr_status=? WHERE id=? AND item_id=? AND version=?",
            (state, str(part_id), str(item_id), version))
    if state == "pending":
        notify.set()
    return {"id": str(part_id), "ocr_status": state}


@router.get("/api/items/{item_id}/parts/{part_id}/file")
def part_file(item_id: UUID, part_id: UUID):
    with db() as conn:
        part = conn.execute(
            "SELECT * FROM item_parts WHERE id=? AND item_id=? AND version=?",
            (str(part_id), str(item_id), committed_version(conn, str(item_id)))).fetchone()
        if part is None or not part["digest"]:
            raise HTTPException(404, "Original not found.")
        digest, mime = part["digest"], part["mime"]
        filename = (part["filename"] or digest) if part["kind"] == "file" else None
    return FileResponse(original_path(digest), media_type=mime or "application/octet-stream", filename=filename,
                        headers={"Content-Security-Policy": "sandbox"})
