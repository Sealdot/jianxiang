from __future__ import annotations


import ipaddress
import os
import re
import sqlite3
import subprocess
import tempfile
import unicodedata
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from html import escape
from typing import Literal
from urllib.parse import urlencode, urlsplit
from uuid import UUID, uuid4

from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

from . import timeline, archive, assist, auth, auto_archive, config, drafts, item_export, items, knowledge, organize, search, semantic
from .content import validate_url
from .schema import VERSION, identity
from .build import manifest
from .jobs import Worker
from .store import DATA, IMAGE_TYPES, ROOT, VIDEO_TYPES, StorageLayoutError, db, initialize, original_directory, original_path, required, rows, save_file

Kind = Literal["book", "method", "ai", "other"]
Reading = Literal["want", "reading", "finished"]
Purchase = Literal["unset", "want", "bought"]
worker = Worker()


@asynccontextmanager
async def lifespan(_app):
    import fcntl
    config.validate()
    manifest()
    DATA.mkdir(parents=True,exist_ok=True,mode=0o700)
    guard=open(DATA/".service.lock","a")
    try:fcntl.flock(guard,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except OSError:
        guard.close();raise RuntimeError("This library is already running.")
    initialize()
    auth.owner_key()
    timeline.setup()
    knowledge.setup()
    auto_archive.setup()
    drafts.worker.start()
    worker.thread.start()
    knowledge.worker.thread.start()
    yield
    worker.stop.set()
    worker.wake.set()
    knowledge.worker.stop.set()
    knowledge.worker.wake.set()
    worker.thread.join(timeout=10)
    knowledge.worker.thread.join(timeout=10)
    drafts.worker.close()
    guard.close()


app = FastAPI(title="Jianxiang", docs_url=None, redoc_url=None, lifespan=lifespan)


@app.exception_handler(StorageLayoutError)
async def storage_error(_request, error):
    return JSONResponse({"detail": str(error)}, status_code=503)


def loopback(host):
    if host == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


_RECORD_ID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
_RECORD_SOURCE = re.compile(
    rf"/api/(?:items/{_RECORD_ID}(?:/versions/[0-9]+|/parts/{_RECORD_ID}/file)?"
    rf"|items/(?:captures|thoughts|cards)/{_RECORD_ID}|captures/{_RECORD_ID}(?:/materials/{_RECORD_ID})?"
    rf"|(?:cards|thoughts)/{_RECORD_ID})/?"
)


def old_source_navigation(request):
    if request.method not in ("GET", "HEAD") or not _RECORD_SOURCE.fullmatch(request.url.path):
        return False
    headers = request.headers
    return (headers.get("sec-fetch-mode") == "navigate" or headers.get("sec-fetch-dest") == "document"
            or ("authorization" not in headers and "text/html" in headers.get("accept", "")))


def confirm_old_source(request):
    # An already-rendered older page cannot tell us which library issued its record UUID.
    with db() as conn:
        ids = identity(conn)
    query = {k: request.query_params[k] for k in ("read_part", "as_text") if k in request.query_params}
    query.update(jx_library=ids["libraryId"], jx_instance=ids["serverInstanceId"])
    href = escape(request.url.path + "?" + urlencode(query), quote=True)
    suffix = escape(ids["libraryId"][-8:])
    return HTMLResponse(
        '<!doctype html><html lang="en"><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width, initial-scale=1">'
        '<title>Confirm library · Jianxiang</title><main><h1>Confirm the original library</h1>'
        f'<p>This older link has no library ID. The current library ID ends in <strong>{suffix}</strong>.</p>'
        f'<p><a href="{href}">Open the original in this library</a></p>'
        '<p><a href="/#search">Back to search</a></p></main></html>',
        status_code=409, headers={"Cache-Control": "private, no-store", "X-Content-Type-Options": "nosniff",
                                  "Content-Security-Policy": "default-src \'none\'; frame-ancestors \'none\'; base-uri \'none\'"},
    )


@app.middleware("http")
async def access(request: Request, next_handler):
    path = request.url.path
    if path.startswith("/api/"):
        origin = request.headers.get("origin")
        if request.method not in ("GET", "HEAD") and origin and urlsplit(origin).netloc != request.headers.get("host"):
            return JSONResponse({"detail": "Submit from the Jianxiang page."}, status_code=403)
        local = loopback(request.client.host if request.client else "") and loopback(request.url.hostname or "")
        sandbox = local and (config.PROFILE == "demo" or (config.PROFILE == "test" and os.getenv("JX_TEST_OPEN") == "1"))
        if path != "/api/pair" and not sandbox and not auth.device(request):
            return JSONResponse({"detail":"Device unpaired or access revoked."},status_code=401)
        if path != "/api/pair" and request.method not in ("GET","HEAD") and os.getenv("JX_READ_ONLY")=="1":
            return JSONResponse({"detail":"Read-only during migration."},status_code=503)
        expected = request.headers.get("x-jx-library")
        instance = request.headers.get("x-jx-instance")
        # A new tab, an image and a normal download cannot carry the app's X-JX headers.
        link_library = request.query_params.get("jx_library")
        link_instance = request.query_params.get("jx_instance")
        guarded_link = link_library is not None or link_instance is not None
        if expected or instance or guarded_link:
            with db() as conn:
                ids = identity(conn)
            header_changed = ((expected and expected != ids["libraryId"]) or
                              (instance and instance != ids["serverInstanceId"]))
            link_changed = guarded_link and (link_library, link_instance) != (ids["libraryId"], ids["serverInstanceId"])
            if header_changed or link_changed:
                return JSONResponse({"detail":"The library or server instance has changed. Reopen from the original library."},
                                    status_code=409, headers={"Cache-Control":"private, no-store"})
        if not (guarded_link or (expected and instance)) and old_source_navigation(request):
            return confirm_old_source(request)
    result = await next_handler(request)
    result.headers["X-Content-Type-Options"] = "nosniff"
    if path.startswith("/api/"):
        result.headers["Cache-Control"] = "private, no-store"
    return result


# items.router first: its literal sub-paths (e.g. .../staging) must win over the
# generic two-segment /api/items/{kind}/{key} route in organize.router.
for router in (timeline.router, item_export.router, assist.router, items.router, auth.router, organize.router, search.router, semantic.router, drafts.router, archive.router, knowledge.router, auto_archive.router):
    app.include_router(router)

@app.get("/livez")
def live():
    return {"alive":True}

@app.get("/readyz")
def readiness():
    try:
        with db() as conn: conn.execute("SELECT 1 FROM metadata").fetchone()
        if not worker.thread.is_alive() or not drafts.worker.thread.is_alive() or not os.access(original_directory(),os.W_OK):
            raise OSError("worker/storage")
    except (OSError,sqlite3.Error):
        raise HTTPException(503,"Storage or background workers are not ready.")
    return {"ready":True,"schemaVersion":VERSION}

@app.get("/api/health")
def health():
    with db() as conn:ids=identity(conn)
    return {"ok":True,**ids,"schemaVersion":VERSION,"profile":config.PROFILE,"provider":config.MODEL_MODE,"version":"3.1.0","buildId":manifest()[0],
            "capabilities":["share","outbox","clues","topics","drafts","export","restore","devices","items","timeline"]}

def iso(value: datetime):
    if value.tzinfo is None:
        raise HTTPException(422, "Include a time zone.")
    return value.astimezone(timezone.utc).isoformat()


def now():
    return iso(datetime.now(timezone.utc))


def validate_url(value):  # kept for the shared captures path; see content.validate_url
    try:
        parts = urlsplit(value or "")
        if parts.scheme in ("https", "http") and parts.hostname and not (parts.username or parts.password):
            _ = parts.port
            return
    except ValueError:
        pass
    raise HTTPException(422, "Enter a full HTTP or HTTPS URL.")


@app.put("/api/captures/{key}")
async def receive_capture(key: UUID, request: Request, kind: Literal["image", "link", "text"], captured_at: datetime,
                          source: str = Query(min_length=1, max_length=100),
                          url: str | None = Query(None, max_length=8192),
                          filename: str | None = Query(None, max_length=255)):
    at = iso(captured_at)
    file = None
    original = None
    if kind == "text":
        file = await save_file(request, {"text/plain"})
        if file[2] > 400000: raise HTTPException(413,"Text too long.")
        try: original = original_path(file[0]).read_bytes().decode("utf-8")
        except UnicodeError: raise HTTPException(422,"UTF-8 text required.")
        if not original.strip(): raise HTTPException(422,"Shared text is empty.")
    elif kind == "link":
        validate_url(url)
    else:
        url = None
        file = await save_file(request, IMAGE_TYPES)
    digest = file[0] if file else None
    with db(write=True) as conn:
        existing = conn.execute("SELECT * FROM captures WHERE id=?", (str(key),)).fetchone()
        if existing:
            if (existing["kind"], existing["url"], existing["digest"]) != (kind, url, digest):
                raise HTTPException(409, "This ID already refers to another original.")
        else:
            if file:
                conn.execute("INSERT OR IGNORE INTO files VALUES(?,?,?)", file)
            conn.execute("""INSERT INTO captures(id,kind,captured_at,source,url,digest,filename,ocr_status,content_status,original_text)
                            VALUES(?,?,?,?,?,?,?,?,?,?)""",
                         (str(key), kind, at, source, url, digest, filename,
                          "pending" if kind=="image" else "not_requested", "available" if file else "pending",original))
        result = required(conn, "captures", key)
    worker.wake.set()
    return result


class Recognition(BaseModel):
    status: Literal["done", "failed"]
    text: str = Field(max_length=500000)
    candidate: str | None = Field(default=None, max_length=240)


@app.put("/api/captures/{key}/ocr")
def save_recognition(key: UUID, body: Recognition):
    with db(write=True) as conn:
        item = required(conn, "captures", key)
        if item["kind"] != "image":
            raise HTTPException(422, "Text recognition only supports images.")
        # The service can still recognize a photo if a device could not process it.
        if body.status == "done" and body.text.strip():
            conn.execute("UPDATE captures SET ocr_status='done',ocr_text=?,candidate=? WHERE id=? AND ocr_status IN ('pending','failed','processing')",
                         (body.text, body.candidate, str(key)))
    return {"id": key}


class Confirm(BaseModel):
    title: str = Field(min_length=1, max_length=240)
    kind: Kind = "book"


def clean_title(title):
    value = title.strip()
    if not value:
        raise HTTPException(422, "Enter a title.")
    return value, unicodedata.normalize("NFKC", value).casefold()


@app.put("/api/captures/{key}/confirm")
def confirm(key: UUID, body: Confirm):
    title, lookup = clean_title(body.title)
    with db(write=True) as conn:
        capture = required(conn, "captures", key)
        if capture["card_id"]:
            return required(conn, "cards", capture["card_id"])
        conn.execute("INSERT OR IGNORE INTO cards(id,kind,title,title_key,created_at) VALUES(?,?,?,?,?)",
                     (str(uuid4()), body.kind, title, lookup, now()))
        card = dict(conn.execute("SELECT * FROM cards WHERE kind=? AND title_key=?", (body.kind, lookup)).fetchone())
        conn.execute("UPDATE captures SET card_id=? WHERE id=?", (card["id"], str(key)))
        return card


class CardEdit(BaseModel):
    title: str | None = Field(default=None, min_length=1, max_length=240)
    reading: Reading | None = None
    purchase: Purchase | None = None


@app.patch("/api/cards/{key}")
def edit_card(key: UUID, body: CardEdit, request:Request):
    with db(write=True) as conn:
        current = required(conn, "cards", key)
        changed={k:v for k,v in body.model_dump(exclude_none=True).items() if v!=current[k]}
        if not changed:return current
        if current["version"]>1 and request.headers.get("If-Match")!=str(current["version"]):
            raise HTTPException(409,"This record has other changes. Reload it and update the latest version.")
        if current["kind"] != "book" and (body.reading or body.purchase):
            raise HTTPException(422, "Reading and purchase status apply only to books.")
        title, lookup = clean_title(body.title if body.title is not None else current["title"])
        try:
            conn.execute("UPDATE cards SET title=?,title_key=?,reading=?,purchase=? WHERE id=?",
                         (title, lookup, body.reading or current["reading"], body.purchase or current["purchase"], str(key)))
        except sqlite3.IntegrityError:
            raise HTTPException(409, "Another record of this type has the same title.")
        return required(conn, "cards", key)


class Thought(BaseModel):
    text: str = Field(min_length=1, max_length=100000)
    captured_at: datetime
    source: str = Field(min_length=1, max_length=100)


@app.put("/api/thoughts/{key}")
def save_thought(key: UUID, body: Thought):
    if not body.text.strip():
        raise HTTPException(422, "Enter a thought.")
    at = iso(body.captured_at)
    with db(write=True) as conn:
        conn.execute("INSERT OR IGNORE INTO thoughts(id,text,captured_at,source) VALUES(?,?,?,?)",
                     (str(key), body.text, at, body.source))
        item = required(conn, "thoughts", key)
        if item["text"] != body.text:
            raise HTTPException(409, "This ID already refers to another thought.")
        return item


class Association(BaseModel):
    capture_id: UUID | None = None
    card_id: UUID | None = None


@app.put("/api/thoughts/{key}/association")
def associate(key: UUID, body: Association):
    if body.card_id and body.capture_id:
        raise HTTPException(422, "Choose one related record.")
    with db(write=True) as conn:
        existing=required(conn, "thoughts", key)
        if existing["card_id"]==(str(body.card_id) if body.card_id else None) and existing["capture_id"]==(str(body.capture_id) if body.capture_id else None):return existing
        if existing["version"]>1:raise HTTPException(409,"Reload and update the link using the current version.")
        for table, target in (("cards", body.card_id), ("captures", body.capture_id)):
            if target:
                required(conn, table, target)
        conn.execute("UPDATE thoughts SET card_id=?,capture_id=? WHERE id=?",
                     (str(body.card_id) if body.card_id else None,
                      str(body.capture_id) if body.capture_id else None, str(key)))
        return required(conn, "thoughts", key)


@app.put("/api/captures/{key}/materials/{mid}")
async def add_material(key: UUID, mid: UUID, request: Request, filename: str | None = Query(None, max_length=255), source:str=Query("Added by user",min_length=1,max_length=100)):
    with db() as conn:
        required(conn, "captures", key)
    mime = request.headers.get("content-type", "").split(";")[0].lower()
    file = None
    original = None
    if mime == "text/plain":
        raw = bytearray()
        async for chunk in request.stream():
            raw.extend(chunk)
            if len(raw) > 1_000_000:
                raise HTTPException(413, "Additional text exceeds 1 MB.")
        try:
            original = raw.decode("utf-8")
        except UnicodeDecodeError:
            raise HTTPException(422, "Use UTF-8 text.")
        if not original.strip():
            raise HTTPException(422, "Enter additional text.")
        kind = "text"
    else:
        file = await save_file(request, IMAGE_TYPES | VIDEO_TYPES)
        kind = "image" if mime in IMAGE_TYPES else "video"
    digest = file[0] if file else None
    with db(write=True) as conn:
        if file:
            conn.execute("INSERT OR IGNORE INTO files VALUES(?,?,?)", file)
        conn.execute("INSERT OR IGNORE INTO materials(id,capture_id,kind,text,digest,filename,created_at,source) VALUES(?,?,?,?,?,?,?,?)",
                     (str(mid), str(key), kind, original, digest, filename, now(),source))
        item = required(conn, "materials", mid)
        if (item["capture_id"], item["text"], item["digest"]) != (str(key), original, digest):
            raise HTTPException(409, "This ID already refers to other material.")
        conn.execute("""UPDATE captures SET content_status='supplemented'
                        WHERE id=? AND content_status='missing'""", (str(key),))
        return item


CAPTURES = """SELECT c.*, k.title AS card_title FROM captures c LEFT JOIN cards k ON k.id=c.card_id"""
THOUGHTS = """SELECT t.*, COALESCE(t.card_id,c.card_id) AS linked_card_id,
    k.title AS card_title FROM thoughts t LEFT JOIN captures c ON c.id=t.capture_id
    LEFT JOIN cards k ON k.id=COALESCE(t.card_id,c.card_id)"""
CARDS = """SELECT k.*, (SELECT digest FROM captures c WHERE c.card_id=k.id AND c.deleted=0 AND c.kind='image' AND c.digest IS NOT NULL
    ORDER BY captured_at LIMIT 1) AS cover, (SELECT count(*) FROM captures c WHERE c.card_id=k.id AND c.deleted=0) AS source_count
    FROM cards k"""


@app.get("/api/library")
def library(q: str = Query("", max_length=250),limit:int|None=Query(None,ge=1,le=20000)):
    suffix=" LIMIT "+str(limit) if limit and not q else ""
    with db() as conn:
        captures = rows(conn, CAPTURES + " WHERE c.deleted=0 ORDER BY c.captured_at DESC"+suffix)
        thoughts = rows(conn, THOUGHTS + " WHERE t.deleted=0 ORDER BY t.captured_at DESC"+suffix)
        cards = rows(conn, CARDS + " WHERE k.deleted=0 ORDER BY k.created_at DESC"+suffix)
        totals={k:conn.execute("SELECT count(*) FROM "+k+" WHERE deleted=0").fetchone()[0] for k in ("captures","thoughts","cards")}
        needle = q.strip().casefold()
        if needle:
            def matches(item, *fields):
                return any(needle in (item.get(field) or "").casefold() for field in fields)
            materials = rows(conn, "SELECT capture_id,text,filename FROM materials")
            material_hits = {m["capture_id"] for m in materials if matches(m, "text", "filename")}
            thoughts = [t for t in thoughts if matches(t, "text", "card_title")]
            captures = [c for c in captures if matches(c, "card_title", "candidate", "ocr_text", "url", "original_text",
                                                       "filename") or c["id"] in material_hits]
            linked = {t["linked_card_id"] for t in thoughts} | {c["card_id"] for c in captures}
            cards = [k for k in cards if matches(k, "title", "summary") or k["id"] in linked]
    return {"captures": captures, "thoughts": thoughts, "cards": cards,"totals":totals}


@app.get("/api/captures/{key}")
def capture_detail(key: UUID):
    with db() as conn:
        result = organize.visible(conn, "captures", key)
        result["card_title"] = required(conn, "cards", result["card_id"])["title"] if result["card_id"] else None
        result["materials"] = rows(conn, "SELECT * FROM materials WHERE capture_id=? ORDER BY created_at", (str(key),))
        result["thoughts"] = rows(conn, THOUGHTS + " WHERE t.capture_id=? AND t.deleted=0 ORDER BY t.captured_at DESC", (str(key),))
        return result


@app.get("/api/cards/{key}")
def card_detail(key: UUID):
    with db() as conn:
        result = organize.visible(conn, "cards", key)
        result["captures"] = rows(conn, CAPTURES + " WHERE c.card_id=? AND c.deleted=0 ORDER BY c.captured_at", (str(key),))
        result["thoughts"] = rows(conn, THOUGHTS + " WHERE COALESCE(t.card_id,c.card_id)=? AND t.deleted=0 ORDER BY t.captured_at DESC",
                                  (str(key),))
        return result


@app.get("/api/files/{digest}")
def original_file(digest: str):
    with db() as conn:
        entry = conn.execute("SELECT mime FROM files WHERE digest=?", (digest,)).fetchone()
    if not entry:
        raise HTTPException(404, "Original not found.")
    mime=entry["mime"]
    inline=mime in IMAGE_TYPES or mime in VIDEO_TYPES or mime in {"application/pdf","text/plain"}
    return FileResponse(original_path(digest), media_type=mime, filename=None if inline else digest,
                        headers={"Content-Security-Policy":"sandbox"})


@app.get("/api/previews/{digest}")
def preview(digest: str):
    with db() as conn:
        entry = conn.execute("SELECT mime FROM files WHERE digest=?", (digest,)).fetchone()
    if not entry or entry["mime"] not in IMAGE_TYPES:
        raise HTTPException(404, "Image not found.")
    if entry["mime"] in {"image/png", "image/jpeg", "image/gif", "image/webp", "image/avif"}:
        return original_file(digest)
    previews = DATA / "previews"
    previews.mkdir(exist_ok=True)
    target = previews / (digest + ".jpg")
    if not target.exists():
        fd, temp = tempfile.mkstemp(dir=previews, suffix=".jpg")
        os.close(fd)
        try:
            subprocess.run(["/usr/bin/sips", "-s", "format", "jpeg", "-Z", "1800", str(original_path(digest)),
                            "--out", temp], capture_output=True, check=True, timeout=25)
            os.replace(temp, target)
        except (OSError, subprocess.SubprocessError):
            return original_file(digest)
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
    return FileResponse(target, media_type="image/jpeg")


@app.post("/api/captures/{key}/processing/{action}")
def processing(key:UUID,action:Literal["retry","cancel"]):
    with db(write=True) as conn:
        item=organize.visible(conn,"captures",key)
        field="ocr_status" if item["kind"]=="image" else "content_status"
        if item["kind"]=="text":raise HTTPException(422,"No extraction needed.")
        state="pending" if action=="retry" else "cancelled"
        conn.execute(f"UPDATE captures SET {field}=?,process_version=process_version+1 WHERE id=?",(state,str(key)))
    worker.wake.set()
    return {"status":state}

if (ROOT / "web/dist").is_dir():
    app.mount("/", StaticFiles(directory=ROOT / "web/dist", html=True), name="web")
