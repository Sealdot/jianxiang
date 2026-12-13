"""One-way publication of approved material to Notion and Obsidian. Each receipt is bound to an immutable selection, a destination revision and the requesting device. Reconcile uncertain writes before retrying."""

from __future__ import annotations

import fcntl
import ipaddress
import json
import logging
import os
import re
import secrets
import sqlite3
import threading
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from . import auth
from .content import pack, signature, stamp
from .schema import identity
from .store import DATA, db, read_original, required, rows
from . import knowledge_notion as notion
from . import knowledge_obsidian as obsidian
from . import knowledge_notion_run
from . import knowledge_authority as authority

LOG = logging.getLogger("uvicorn.error")
def known_library(request: Request):
    if not auth.device(request):
        raise HTTPException(401, "Device unpaired or access revoked.")
    if not request.headers.get("x-jx-library") or not request.headers.get("x-jx-instance"):
        raise HTTPException(409, "Verify the library and server instance.")


router = APIRouter(dependencies=[Depends(known_library)])

KINDS = {
    "item": "items", "items": "items",
    "capture": "captures", "captures": "captures",
    "thought": "thoughts", "thoughts": "thoughts",
    "card": "cards", "cards": "cards",
}
# In-process only hook for isolated contract tests. Not a URL switch — the
# adapter still pins api.notion.com; tests inject a fake transport callable.
TRANSPORT = None
# Same rule for temporary file downloads: tests inject a bytes-yielding
# callable; the adapter still enforces the published Notion file hosts.
DOWNLOAD = None

SCHEMA = """
CREATE TABLE IF NOT EXISTS knowledge_targets(
    id TEXT PRIMARY KEY, kind TEXT NOT NULL, key TEXT NOT NULL,
    display TEXT NOT NULL, config TEXT NOT NULL,
    revision INTEGER NOT NULL DEFAULT 1,
    status TEXT NOT NULL DEFAULT 'active',
    created TEXT NOT NULL, updated TEXT NOT NULL,
    UNIQUE(kind,key)
);
CREATE TABLE IF NOT EXISTS knowledge_credentials(
    id TEXT PRIMARY KEY,
    library TEXT NOT NULL, instance TEXT NOT NULL, device TEXT NOT NULL,
    bot_id TEXT NOT NULL, workspace TEXT NOT NULL,
    secret_ref TEXT NOT NULL,
    created TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS knowledge_jobs(
    id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL UNIQUE,
    request TEXT NOT NULL, created TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS knowledge_operations(
    id TEXT PRIMARY KEY, job TEXT NOT NULL REFERENCES knowledge_jobs,
    send_key TEXT NOT NULL UNIQUE,
    record_kind TEXT NOT NULL, record_id TEXT NOT NULL,
    record_version INTEGER NOT NULL, manifest_version INTEGER NOT NULL DEFAULT 0,
    target TEXT NOT NULL REFERENCES knowledge_targets,
    target_revision INTEGER NOT NULL DEFAULT 1,
    library TEXT NOT NULL DEFAULT '', instance TEXT NOT NULL DEFAULT '',
    device TEXT NOT NULL DEFAULT '',
    origin TEXT NOT NULL DEFAULT 'manual',
    requester_device TEXT NOT NULL DEFAULT '', registrar_device TEXT NOT NULL DEFAULT '',
    executor_device TEXT NOT NULL DEFAULT '', authority_version INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL, phase TEXT NOT NULL DEFAULT 'prepared',
    remote_ref TEXT, remote_rev TEXT,
    marker TEXT NOT NULL, selection TEXT NOT NULL DEFAULT '[]',
    payload TEXT NOT NULL, receipt TEXT,
    detail TEXT NOT NULL DEFAULT '', attempt INTEGER NOT NULL DEFAULT 0,
    created TEXT NOT NULL, updated TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS knowledge_ops_record ON knowledge_operations(record_kind,record_id);
CREATE TABLE IF NOT EXISTS knowledge_grants(
    operation TEXT NOT NULL REFERENCES knowledge_operations, version INTEGER NOT NULL,
    requester TEXT NOT NULL, registrar TEXT NOT NULL, executor TEXT NOT NULL,
    reason TEXT NOT NULL, confirmed_at TEXT NOT NULL, PRIMARY KEY(operation,version)
);
CREATE TABLE IF NOT EXISTS knowledge_intents(
    id TEXT PRIMARY KEY, operation TEXT NOT NULL REFERENCES knowledge_operations,
    device TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
    detail TEXT NOT NULL DEFAULT '', created TEXT NOT NULL, updated TEXT NOT NULL
);
"""

_EXPECTED = {
    "knowledge_operations": {
        "manifest_version": "INTEGER NOT NULL DEFAULT 0",
        "target_revision": "INTEGER NOT NULL DEFAULT 1",
        "library": "TEXT NOT NULL DEFAULT ''",
        "instance": "TEXT NOT NULL DEFAULT ''",
        "device": "TEXT NOT NULL DEFAULT ''",
        "origin": "TEXT NOT NULL DEFAULT 'manual'",
        "requester_device": "TEXT NOT NULL DEFAULT ''",
        "registrar_device": "TEXT NOT NULL DEFAULT ''",
        "executor_device": "TEXT NOT NULL DEFAULT ''",
        "authority_version": "INTEGER NOT NULL DEFAULT 0",
        "selection": "TEXT NOT NULL DEFAULT '[]'",
    }
}


def setup():
    """Run once at service start (main.py lifespan). Creates/upgrades tables
    outside any request transaction — executescript would implicitly commit an
    open BEGIN IMMEDIATE, which is why routes must never call this."""
    with db(write=True) as conn:
        for statement in SCHEMA.split(";"):
            if statement.strip():
                conn.execute(statement)
        for table, cols in _EXPECTED.items():
            have = {r["name"] for r in conn.execute(f"PRAGMA table_info({table})")}
            for name, spec in cols.items():
                if name not in have:
                    conn.execute(f"ALTER TABLE {table} ADD COLUMN {name} {spec}")
        # Older rows identify the target's device only. The original requester cannot be inferred.
        conn.execute("""UPDATE knowledge_operations SET
            status=CASE WHEN remote_ref IS NOT NULL OR phase IN ('creating','created','verifying','located','appending','reconciling','verified')
                        THEN 'uncertain' ELSE 'failed' END, detail=?, updated=?
            WHERE requester_device='' AND status IN ('pending','running')""", (authority.MISSING, stamp()))


def _ids(conn):
    ids = identity(conn)
    if not ids.get("libraryId") or not ids.get("serverInstanceId"):
        raise HTTPException(503, "Library identity unavailable.")
    return ids


# ---------------------------------------------------------------------------
# credentials: opaque handles; tokens never enter SQLite, logs or argv
# ---------------------------------------------------------------------------

def _secrets_dir():
    path = DATA / "secrets"
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    return path


def _write_secret(name: str, token: str):
    if not re.fullmatch(r"[A-Za-z0-9-]{8,80}", name):
        raise HTTPException(500, "Invalid credential reference.")
    path = _secrets_dir() / name
    tmp = path.with_name(".write-" + secrets.token_hex(8))
    try:
        with open(tmp, "x", opener=lambda p, f: os.open(p, f | os.O_NOFOLLOW, 0o600)) as out:
            out.write(token)
            out.flush()
            os.fsync(out.fileno())
        os.link(tmp, path)
        folder = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(folder)
        finally:
            os.close(folder)
    finally:
        tmp.unlink(missing_ok=True)


def _read_secret(name: str):
    if not re.fullmatch(r"[A-Za-z0-9-]{8,80}", name or ""):
        return None
    try:
        with open(_secrets_dir() / name, opener=lambda p, f: os.open(p, f | os.O_NOFOLLOW)) as source:
            st = os.fstat(source.fileno())
            if st.st_uid != os.getuid() or st.st_mode & 0o077 or st.st_size > 2048:
                return None
            return source.read(2049).strip() or None
    except OSError:
        return None


def _credential(conn, handle: str, ids, device_id: str | None = None):
    """Resolve a previously issued opaque handle to its record. The handle is
    bound to this library+instance and the device that requested it; requests
    cannot name env vars, keychain items or files."""
    row = conn.execute("SELECT * FROM knowledge_credentials WHERE id=?", (handle,)).fetchone()
    if not row:
        raise HTTPException(422, "Invalid Notion credential reference. Reconnect.")
    row = dict(row)
    if row["library"] != ids["libraryId"] or row["instance"] != ids["serverInstanceId"]:
        raise HTTPException(422, "Credential belongs to another library or instance.")
    if device_id and row["device"] != device_id:
        raise HTTPException(403, "Reconnect on this device to use a different credential.")
    return row


def notion_token(cred_row) -> str | None:
    ref = cred_row["secret_ref"]
    if ref == "env":
        # Deployment injection only; an explicit handle with a stored token is
        # never overridden by the environment.
        return os.getenv("JX_NOTION_TOKEN") or None
    if ref.startswith("file:"):
        return _read_secret(ref[len("file:"):])
    return None


# ---------------------------------------------------------------------------
# record parts & bundles: per-part selection with stable source_part_id
# ---------------------------------------------------------------------------



PART_DEFAULT = {
    "text": True, "link": True, "attachment": True, "clue": False,
    "ocr": False, "ai": False, "thought": False, "material": False,
}


def _part(pid, kind, label, **kw):
    return {"part_id": pid, "kind": kind, "label": label,
            "selected": PART_DEFAULT[kind], **kw}


def _capture_parts(conn, row):
    key = row["id"]
    parts = []
    if row.get("original_text"):
        if row.get("kind") == "link":
            parts.append(_part("web:0", "material", "Page content", text=row["original_text"]))
            if row.get("caption"):
                parts.append(_part("text:0", "text", "My title", text=row["caption"]))
        else:
            parts.append(_part("text:0", "text", "Original text", text=row["original_text"]))
    elif row.get("caption"):
        parts.append(_part("text:0", "text", "Original text", text=row["caption"]))
    if row.get("url"):
        parts.append(_part("link:0", "link", "Source link", url=row["url"]))
    if row.get("digest"):
        parts.append(_part("att:0", "attachment", "Original", digest=row["digest"],
                           filename=row.get("filename"), mime=None, size=None))
    if row.get("ocr_text"):
        parts.append(_part("ocr:0", "ocr", "Recognized text", text=row["ocr_text"]))
    if row.get("summary"):
        parts.append(_part("ai:0", "ai", "AI summary", text=row["summary"]))
    for i, m in enumerate(rows(conn, "SELECT * FROM materials WHERE capture_id=? ORDER BY created_at,id", (key,))):
        if m.get("digest"):
            parts.append(_part("mat:" + m["id"], "material", "Additional material", digest=m["digest"],
                               filename=m.get("filename"), mime=None, size=None))
        elif m.get("text"):
            parts.append(_part("mat:" + m["id"], "material", "Additional material", text=m["text"]))
    for i, n in enumerate(rows(conn, "SELECT * FROM thoughts WHERE capture_id=? AND deleted=0 ORDER BY captured_at,id", (key,))):
        if n.get("text"):
            parts.append(_part("note:" + n["id"], "thought", "My thought", text=n["text"]))
        if n.get("edited_text"):
            parts.append(_part("note:" + n["id"] + ":e", "thought", "My revision", text=n["edited_text"]))
    return parts


def _thought_parts(row):
    parts = [_part("text:0", "text", "Original text", text=row["text"])]
    if row.get("edited_text"):
        parts.append(_part("note:0", "thought", "My revision", text=row["edited_text"]))
    return parts


def _card_parts(conn, row):
    key = row["id"]
    parts = [_part("text:0", "text", "Original text", text=row["title"])]
    if row.get("summary"):
        parts.append(_part("ai:0", "ai", "AI summary", text=row["summary"]))
    for i, s in enumerate(rows(conn, "SELECT * FROM captures WHERE card_id=? AND deleted=0 ORDER BY captured_at,id", (key,))):
        if s.get("original_text"):
            parts.append(_part("src:" + s["id"] + ":t", "material", "Related text", text=s["original_text"]))
        if s.get("url"):
            parts.append(_part("src:" + s["id"] + ":l", "material", "Related link", url=s["url"]))
        if s.get("digest"):
            parts.append(_part("src:" + s["id"] + ":a", "material", "Related original", digest=s["digest"],
                               filename=s.get("filename"), mime=None, size=None))
        if s.get("ocr_text"):
            parts.append(_part("src:" + s["id"] + ":o", "ocr", "Related OCR", text=s["ocr_text"]))
    for i, n in enumerate(rows(conn, """SELECT t.* FROM thoughts t
                LEFT JOIN captures c ON c.id=t.capture_id AND c.deleted=0
                WHERE t.deleted=0 AND COALESCE(t.card_id,c.card_id)=? ORDER BY t.captured_at""", (key,))):
        if n.get("text"):
            parts.append(_part("note:" + n["id"], "thought", "My thought", text=n["text"]))
    return parts


def _item_parts(conn, key, manifest_version):
    parts = []
    for part in rows(conn, "SELECT * FROM item_parts WHERE item_id=? AND version=? ORDER BY position", (key, manifest_version)):
        pid = part["id"]
        if part["kind"] == "text":
            parts.append(_part(pid, "text", "Original text", text=part["text"]))
        elif part["kind"] == "link":
            parts.append(_part(pid, "link", "Source link", url=part["url"]))
        elif part.get("digest"):
            parts.append(_part(pid, "attachment", "Original", digest=part["digest"], filename=part.get("filename"),
                               mime=part.get("mime"), size=part.get("size")))
        if part.get("ocr_text"):
            parts.append(_part("ocr:" + pid, "ocr", "Recognized text", text=part["ocr_text"]))
        if part.get("fetch_text"):
            parts.append(_part("web:" + pid, "material", "Page content", text=part["fetch_text"]))
    row = required(conn, "items", key)
    if row.get("note"):
        parts.append(_part("note:0", "thought", "My note", text=row["note"]))
    return parts, row


def _record(conn, kind, key, version):
    """Load row + resolve the public version and manifest version. For items
    the logical items.version may differ from the newest committed
    item_versions manifest — both are pinned into the operation."""
    if kind == "items":
        row = required(conn, "items", key)
        if row.get("deleted"):
            raise HTTPException(410, "Record moved to Recently Deleted.")
        manifest = conn.execute(
            "SELECT MAX(version) FROM item_versions WHERE item_id=?", (key,)).fetchone()[0] or 0
        if version and version != row["version"]:
            raise HTTPException(409, "The record changed. Refresh the preview.")
        return row, row["version"], manifest
    row = required(conn, kind, key)
    if row.get("deleted"):
        raise HTTPException(410, "Record moved to Recently Deleted.")
    if version and version != row["version"]:
        raise HTTPException(409, "The record changed. Refresh the preview.")
    return row, row["version"], 0


def all_parts(conn, kind, row, manifest_version):
    if kind == "items":
        parts, _row = _item_parts(conn, row["id"], manifest_version)
    elif kind == "captures":
        parts = _capture_parts(conn, row)
    elif kind == "thoughts":
        parts = _thought_parts(row)
    else:
        parts = _card_parts(conn, row)
    if row.get("clue"):
        parts.append(_part("clue:0", "clue", "Personal clue", text=row["clue"]))
    for part in parts:
        if part.get("digest") and (part.get("size") is None or not part.get("mime")):
            blob = conn.execute("SELECT size,mime FROM files WHERE digest=?", (part["digest"],)).fetchone()
            if blob:
                part.update(size=blob["size"], mime=blob["mime"])
    return parts


def record_bundle(conn, kind, key, version, selection, *, include_tags=True):
    """Build the frozen bundle for `selection` (a set of part_ids, or None for
    defaults). parts always carries every candidate so the preview can render
    the full selection list."""
    row, resolved, manifest_version = _record(conn, kind, key, version)
    parts = all_parts(conn, kind, row, manifest_version)
    known = {p["part_id"] for p in parts}
    chosen = {p["part_id"] for p in parts if p["selected"]} if selection is None else set(selection)
    unknown = chosen - known
    if unknown:
        raise HTTPException(422, "Unknown part in selection: " + ",".join(sorted(unknown)[:3]))
    picked = [p for p in parts if p["part_id"] in chosen]
    bundle = {
        "ref": {"kind": kind, "id": key, "version": resolved,
                "manifest_version": manifest_version},
        "source": row.get("source") or ("Card" if kind == "cards" else ""),
        "captured_at": row.get("captured_at") or row.get("created_at") or "",
        "tags": json.loads(row.get("tags") or "[]") if include_tags else [],
        "parts": parts,
        "selection": sorted(chosen),
        "words": [{"label": p["label"], "text": p["text"]}
                  for p in picked if p.get("text") and p["kind"] != "clue"],
        "links": [p["url"] for p in picked if p.get("url")],
        "attachments": [{"part_id": p["part_id"], "digest": p["digest"],
                         "filename": p.get("filename"), "mime": p.get("mime"),
                         "size": p.get("size")}
                        for p in picked if p["kind"] in ("attachment", "material") and p.get("digest")],
        "clue": next((p["text"] for p in picked if p["kind"] == "clue"), ""),
    }
    ids = _ids(conn)
    bundle["marker"] = (f"JX-{ids['libraryId']}-{kind}-{key}"
                        f"-v{resolved}m{manifest_version}")
    bundle["title"] = _title(bundle)
    bundle["content_sha"] = signature({
        "ref": bundle["ref"], "selection": bundle["selection"],
        "words": bundle["words"],
        "links": bundle["links"], "clue": bundle["clue"],
        "attachments": bundle["attachments"],
        "source": bundle["source"], "captured_at": bundle["captured_at"],
        "tags": bundle["tags"],
    })
    return bundle


def _title(bundle):
    for piece in bundle["words"]:
        if piece["text"].strip():
            return " ".join(piece["text"].split())[:80]
    for link in bundle["links"]:
        return link[:80]
    for a in bundle["attachments"]:
        if a.get("filename"):
            return a["filename"][:80]
    return "Untitled record"


# ---------------------------------------------------------------------------
# targets + credentials
# ---------------------------------------------------------------------------

def _device(request: Request, required_auth=True):
    device = auth.device(request)
    if device is None and required_auth:
        raise HTTPException(401, "Device unpaired or access revoked.")
    return device


def target_view(row, ids=None):
    cfg = json.loads(row["config"])
    public = {k: v for k, v in cfg.items() if k != "credential"}
    view = {"id": row["id"], "target": row["id"], "kind": row["kind"],
            "display": row["display"], "revision": row["revision"],
            "status": row["status"], "config": public,
            "created": row["created"], "updated": row["updated"]}
    if cfg.get("device"):
        view["device"] = cfg["device"]
    if cfg.get("vault"):
        view["vault"] = cfg["vault"]
    if cfg.get("subdir") is not None:
        view["subdir"] = cfg.get("subdir") or ""
    if ids:
        view["libraryId"] = ids["libraryId"]
        view["serverInstanceId"] = ids["serverInstanceId"]
    return view


@router.get("/api/knowledge/targets")
def targets():
    with db() as conn:
        ids = _ids(conn)
        return [target_view(r, ids) for r in rows(conn, "SELECT * FROM knowledge_targets ORDER BY created")]


class NotionConnect(BaseModel):
    token: str | None = Field(default=None, max_length=200)


def _loopback(host):
    try:
        return ipaddress.ip_address(host or "").is_loopback
    except ValueError:
        return (host or "").lower() == "localhost"


@router.post("/api/knowledge/targets/notion/connect")
def notion_connect(body: NotionConnect, request: Request):
    device = _device(request)
    local = _loopback(request.client.host if request.client else "") and _loopback(request.url.hostname)
    if not local and (request.url.scheme != "https" or not body.token):
        raise HTTPException(403, "Enter credentials over HTTPS. Server credentials require a local connection.")
    token = (body.token or os.getenv("JX_NOTION_TOKEN") or "").strip()
    if not token:
        raise HTTPException(422, "Missing Notion integration credential.")
    try:
        me = notion.NotionClient(token, transport=TRANSPORT).verify()
        bot_id = str(UUID(me["id"]))
        if me.get("type") != "bot" or not isinstance(me.get("bot"), dict):
            raise ValueError()
    except (KeyError, ValueError):
        raise HTTPException(422, "Cannot verify the Notion integration.")
    except notion.NotionError as error:
        raise HTTPException(422, "Cannot connect to Notion (" + error.code + ")")
    workspace = me["bot"].get("workspace_name") or me.get("name") or "Notion integration"
    handle = str(uuid4())
    with db(write=True) as conn:
        ids = _ids(conn)
        secret_ref = "env"
        if body.token:
            _write_secret("cred-" + handle, token)
            secret_ref = "file:cred-" + handle
        conn.execute("INSERT INTO knowledge_credentials VALUES(?,?,?,?,?,?,?,?)",
                     (handle, ids["libraryId"], ids["serverInstanceId"], device["id"],
                      bot_id, workspace, secret_ref, stamp()))
    return {"credential": handle, "account": workspace, "bot_id": bot_id, "bot": True}


class NotionTarget(BaseModel):
    confirm_rebind: bool = False
    credential: str = Field(min_length=1, max_length=64)
    data_source: str = Field(min_length=1, max_length=100)
    title_property: str | None = Field(default=None, max_length=100)
    marker_property: str | None = Field(default=None, max_length=100)
    on_new_version: str = Field(default="new_page", pattern="^new_page$")


def _title_mapping(source: dict, wanted: str | None):
    props = source.get("properties") or {}
    titled = {name: p for name, p in props.items() if p.get("type") == "title"}
    if wanted:
        prop = props.get(wanted)
        if not prop or prop.get("type") != "title":
            raise HTTPException(422, "Choose a title property.")
        return {"name": wanted, "id": prop.get("id"), "type": "title"}
    if len(titled) != 1:
        raise HTTPException(422, "Select the title property explicitly.")
    name, prop = next(iter(titled.items()))
    return {"name": name, "id": prop.get("id"), "type": "title"}


@router.post("/api/knowledge/targets/notion")
def notion_target(body: NotionTarget, request: Request):
    device = _device(request)
    try:
        source_id = str(UUID(body.data_source))
    except ValueError:
        raise HTTPException(422, "Enter the full Notion data source ID.")
    with db() as conn:
        ids = _ids(conn)
        cred = _credential(conn, body.credential, ids, device["id"])
    token = notion_token(cred)
    if not token:
        raise HTTPException(422, "Credential unavailable. Reconnect to Notion.")
    client = notion.NotionClient(token, transport=TRANSPORT)
    try:
        me = client.verify()
        if me.get("type") != "bot" or str(UUID(me["id"])) != cred["bot_id"]:
            raise ValueError()
        source = client.data_source(source_id)
        if str(UUID(source["id"])) != source_id or source.get("in_trash"):
            raise ValueError()
    except (ValueError, KeyError):
        raise HTTPException(422, "Workspace, integration or data source mismatch.")
    except notion.NotionError as error:
        raise HTTPException(422, "Cannot read the approved data source (" + error.code + ")")
    properties = source.get("properties") or {}
    marker = properties.get(body.marker_property) if body.marker_property else None
    if body.marker_property and (not marker or marker.get("type") != "rich_text" or not marker.get("id")):
        raise HTTPException(422, "Select a valid text property as an identifier.")
    title = _title_mapping(source, body.title_property)
    if not title.get("id"):
        raise HTTPException(422, "Missing stable title property ID.")
    name = "".join(t.get("plain_text", "") for t in source.get("title", [])) or "Notion data source"
    config_doc = {"credential": body.credential, "data_source": source_id, "title_property": title,
                  "marker_property": body.marker_property, "marker_id": marker["id"] if marker else None,
                  "bot_id": cred["bot_id"], "workspace": cred["workspace"], "on_new_version": "new_page",
                  "device": device["id"]}
    with db(write=True) as conn:
        _credential(conn, body.credential, _ids(conn), device["id"])
        key = "ds:" + source_id
        old = conn.execute("SELECT * FROM knowledge_targets WHERE kind='notion' AND key=?", (key,)).fetchone()
        if old:
            old = dict(old)
            previous = json.loads(old["config"])
            owner_changed = previous.get("device") != device["id"]
            if owner_changed and (not body.confirm_rebind or
                    (old["status"] == "active" and authority.active(conn, previous.get("device")))):
                raise HTTPException(409, "Revoke the previous registration and explicitly confirm the new device.")
            if any(previous.get(k) != config_doc.get(k) for k in ("data_source", "bot_id", "title_property", "marker_property", "marker_id")):
                raise HTTPException(409, "The destination identity or fields differ. Review the mapping.")
            revision = old["revision"] + int(old["status"] != "active" or owner_changed)
            conn.execute("UPDATE knowledge_targets SET config=?,status='active',revision=?,updated=? WHERE id=?",
                         (pack(config_doc), revision, stamp(), old["id"]))
            return target_view(required(conn, "knowledge_targets", old["id"]), ids)
        ident = str(uuid4())
        conn.execute("INSERT INTO knowledge_targets VALUES(?,?,?,?,?,1,'active',?,?)",
                     (ident, "notion", key, name, pack(config_doc), stamp(), stamp()))
        return target_view(required(conn, "knowledge_targets", ident), ids)


class ObsidianTarget(BaseModel):
    vault: str = Field(min_length=8, max_length=64)   # opaque vault id chosen on Mac
    name: str = Field(min_length=1, max_length=120)   # display name only
    subdir: str = Field(default="", max_length=200)   # display string, no server path


@router.post("/api/knowledge/targets/obsidian")
def obsidian_target(body: ObsidianTarget, request: Request):
    """Register an authorized vault. The server stores only the opaque vault
    id, the paired device id and a display name — never a filesystem path. One
    vault is unique per device+library."""
    if "/" in body.vault or "\\" in body.vault or body.vault.startswith("."):
        raise HTTPException(422, "Use an opaque vault ID, never a filesystem path.")
    device = _device(request)
    try:
        subdir = obsidian.valid_subdir(body.subdir)
    except ValueError as e:
        raise HTTPException(422, str(e))
    with db(write=True) as conn:
        ids = _ids(conn)
        found = conn.execute("SELECT name FROM devices WHERE id=?", (device["id"],)).fetchone()
        device_name = found["name"] if found else ""
        key = f"{device['id']}:{body.vault}"
        config_doc = {"device": device["id"], "device_name": device_name,
                      "vault": body.vault, "subdir": subdir}
        old = conn.execute(
            "SELECT * FROM knowledge_targets WHERE kind='obsidian' AND key=?", (key,)).fetchone()
        if old:
            if old["status"] != "active":
                conn.execute("UPDATE knowledge_targets SET status='active',revision=revision+1,updated=? WHERE id=?",
                             (stamp(), old["id"]))
            return target_view(required(conn, "knowledge_targets", old["id"]), ids)
        ident = str(uuid4())
        display = body.name + ("/" + subdir if subdir else "")
        conn.execute("INSERT INTO knowledge_targets VALUES(?,?,?,?,?,1,'active',?,?)",
                     (ident, "obsidian", key, display, pack(config_doc), stamp(), stamp()))
        return target_view(required(conn, "knowledge_targets", ident), ids)


class TargetPatch(BaseModel):
    revision: int = Field(ge=1)
    display: str | None = Field(default=None, min_length=1, max_length=120)
    title_property: str | None = Field(default=None, max_length=100)
    marker_property: str | None = Field(default=None, max_length=100)
    on_new_version: str | None = Field(default=None, pattern="^new_page$")
    confirm: bool = False


@router.patch("/api/knowledge/targets/{target}")
def reconfirm_target(target: UUID, body: TargetPatch, request: Request):
    if not body.confirm:
        raise HTTPException(409, "Confirm destination changes explicitly.")
    device = _device(request)
    with db() as conn:
        ids = _ids(conn)
        row = required(conn, "knowledge_targets", str(target))
        cfg = json.loads(row["config"])
        if cfg.get("device") != device["id"]:
            raise HTTPException(403, "Change permissions on the device that registered this destination.")
        if body.revision != row["revision"] or row["status"] != "active":
            raise HTTPException(409, "Destination changed. Refresh and confirm.")
        cred = _credential(conn, cfg["credential"], ids, device["id"]) if row["kind"] == "notion" else None
    if cred:
        token = notion_token(cred)
        if not token:
            raise HTTPException(422, "Credential unavailable. Reconnect.")
        client = notion.NotionClient(token, transport=TRANSPORT)
        try:
            me = client.verify()
            if str(UUID(me["id"])) != cfg["bot_id"]:
                raise ValueError()
            source = client.data_source(cfg["data_source"])
            if str(UUID(source["id"])) != cfg["data_source"]:
                raise ValueError()
        except (ValueError, KeyError, notion.NotionError):
            raise HTTPException(422, "Cannot verify the registered integration and destination.")
        cfg["title_property"] = _title_mapping(source, body.title_property or cfg["title_property"]["name"])
        label = body.marker_property if body.marker_property is not None else cfg.get("marker_property")
        marker = (source.get("properties") or {}).get(label) if label else None
        if label and (not marker or marker.get("type") != "rich_text" or not marker.get("id")):
            raise HTTPException(422, "The archive ID must be a text property.")
        cfg.update(marker_property=label or None, marker_id=marker["id"] if marker else None)
    with db(write=True) as conn:
        changed = conn.execute("""UPDATE knowledge_targets SET display=?,config=?,revision=revision+1,updated=?
            WHERE id=? AND status='active' AND revision=?""",
            (body.display or row["display"], pack(cfg), stamp(), str(target), body.revision)).rowcount
        if not changed:
            raise HTTPException(409, "Destination changed. Refresh and confirm.")
        conn.execute("UPDATE knowledge_operations SET status='failed',detail='Destination revision changed. Refresh the preview.' WHERE target=? AND status='pending'", (str(target),))
        from .auto_archive import refresh_rules
        refresh_rules(conn)
        return target_view(required(conn, "knowledge_targets", str(target)), ids)


@router.delete("/api/knowledge/targets/{target}")
def revoke_target(target: UUID, request: Request):
    """Revoke the target. Pending sends for it stop being picked up; finished
    receipts stay readable. Originals are never touched."""
    with db(write=True) as conn:
        row = conn.execute("SELECT * FROM knowledge_targets WHERE id=?", (str(target),)).fetchone()
        if not row:
            raise HTTPException(404, "Archive destination not found.")
        if json.loads(row["config"]).get("device") != _device(request)["id"]:
            raise HTTPException(403, "Disconnect on the device that approved this destination.")
        conn.execute("""UPDATE knowledge_targets SET status='revoked',updated=? WHERE id=?""",
                     (stamp(), str(target)))
        conn.execute("""UPDATE knowledge_operations SET status='failed',
                        detail='Destination revoked',updated=?
                        WHERE target=? AND status='pending'""",
                     (stamp(), str(target)))
        from .auto_archive import refresh_rules
        refresh_rules(conn)
    return {"revoked": True}



# ---------------------------------------------------------------------------
# preview + archive
# ---------------------------------------------------------------------------

class RecordRef(BaseModel):
    kind: str = Field(min_length=1, max_length=20)
    id: UUID
    version: int | None = Field(default=None, ge=1)


def _resolve_ref(ref: RecordRef):
    kind = KINDS.get(ref.kind.lower())
    if not kind:
        raise HTTPException(422, "Invalid record type: " + ref.kind)
    return kind, str(ref.id)


def _sel_key(kind, key):
    return f"{kind}:{key}"


def _preview_hash(bundles, trows, ids):
    return signature({
        "library": ids["libraryId"], "instance": ids["serverInstanceId"],
        "records": [{"ref": b["ref"], "selection": b["selection"],
                     "content_sha": b["content_sha"]} for b in bundles],
        "targets": [(t["id"], t["revision"]) for t in trows],
    })


def _part_view(p):
    view = {"part_id": p["part_id"], "kind": p["kind"], "label": p["label"],
            "selected": p["selected"]}
    for k in ("filename", "size", "mime"):
        if p.get(k) is not None:
            view[k] = p[k]
    if p.get("text") is not None:
        view["text"] = p["text"][:240]
        view["text_length"] = len(p["text"])
    if p.get("url"):
        view["url"] = p["url"]
    return view


def _bundle_view(b):
    return {"ref": b["ref"], "title": b["title"], "marker": b["marker"],
            "content_sha": b["content_sha"],
            "source": b["source"], "captured_at": b["captured_at"],
            "tags": b["tags"], "clue": b["clue"],
            "words": b["words"], "links": b["links"],
            "attachments": b["attachments"],
            "parts": [_part_view(p) for p in b["parts"]],
            "selection": b["selection"]}


@router.post("/api/knowledge/preview")
def preview(body: dict, request: Request):
    _device(request)
    records = [RecordRef(**r) for r in body.get("records") or []]
    selection = {str(k): [str(i) for i in (v or [])]
                 for k, v in (body.get("selection") or {}).items()}
    wanted_targets = [str(t) for t in (body.get("targets") or [])]
    if not records or len(records) > 100 or len(wanted_targets) > 10:
        raise HTTPException(422, "Preview 1 to 100 records and up to 10 destinations.")
    with db() as conn:
        ids = _ids(conn)
        bundles, missing = [], []
        for ref in records:
            kind, key = _resolve_ref(ref)
            try:
                sel = selection.get(_sel_key(kind, key), selection.get(_sel_key(ref.kind, key)))
                bundles.append(record_bundle(conn, kind, key, ref.version,
                                             set(sel) if sel is not None else None))
            except HTTPException as e:
                if e.status_code in (404, 410):
                    missing.append({"kind": ref.kind, "id": str(ref.id), "reason": e.detail})
                else:
                    raise
        trows = []
        for tid in wanted_targets:
            row = conn.execute("SELECT * FROM knowledge_targets WHERE id=?", (tid,)).fetchone()
            if not row:
                raise HTTPException(404, "Archive destination not found.")
            trows.append(dict(row))
        return {"records": [_bundle_view(b) for b in bundles], "missing": missing,
                "targets": [target_view(t, ids) for t in trows],
                "previewHash": _preview_hash(bundles, trows, ids)}


def _send_key(ids, bundle, target):
    return signature({"library": ids["libraryId"], "instance": ids["serverInstanceId"],
                      "record": bundle["ref"], "selection": bundle["selection"],
                      "target": [target["id"], target["revision"]],
                      "content": bundle["content_sha"], "marker": bundle["marker"]})


def operation_view(op, conn=None):
    receipt = json.loads(op["receipt"]) if op["receipt"] else None
    needs_consent = not op.get("requester_device") or (conn is not None and not authority.active(conn, op["requester_device"]))
    state, detail = op["status"], op["detail"]
    if needs_consent and state in ("pending", "running"):
        state = "uncertain" if authority.could_have_published(op) or (op.get("executor_device") and state == "running") else "failed"
        detail = authority.REVOKED if op.get("requester_device") else authority.MISSING
    return {"id": op["id"], "record": {"kind": op["record_kind"], "id": op["record_id"],
                                       "version": op["record_version"],
                                       "manifest_version": op.get("manifest_version", 0)},
            "target": op["target"], "target_kind": op.get("target_kind"),
            "target_display": op.get("target_display"),
            "target_revision": op.get("target_revision"),
            "status": state, "phase": op["phase"], "attempt": op["attempt"],
            "remote_ref": op["remote_ref"], "receipt": receipt, "selection": json.loads(op.get("selection") or "[]"),
            "needs_reauthorization": needs_consent, "origin": op["origin"],
            "authorization": {"requester": op.get("requester_device") or None, "registrar": op.get("registrar_device") or None,
                              "executor": op.get("executor_device") or None, "version": op.get("authority_version", 0)},
            "detail": detail, "updated": op["updated"]}


def job_view(conn, job):
    ops = rows(conn, """SELECT o.*, t.display AS target_display, t.kind AS target_kind
                        FROM knowledge_operations o JOIN knowledge_targets t ON t.id=o.target
                        WHERE o.send_key IN (SELECT value FROM json_each(?))
                        ORDER BY o.created,o.id""",
               (pack(json.loads(job["request"])["send_keys"]),))
    return {"id": job["id"], "created": job["created"],
            "operations": [operation_view(o, conn) for o in ops]}


class ArchiveRequest(BaseModel):
    records: list[RecordRef] = Field(min_length=1, max_length=100)
    targets: list[UUID] = Field(min_length=1, max_length=10)
    selection: dict[str, list[str]] = Field(default_factory=dict)
    previewHash: str = Field(pattern="^[0-9a-f]{64}$")


@router.post("/api/knowledge/archive")
def archive(body: ArchiveRequest, request: Request):
    device = _device(request)
    device_id = device["id"]
    with db(write=True) as conn:
        ids = _ids(conn)
        if not authority.active(conn, device_id):
            raise HTTPException(401, "The requesting device lost access.")
        bundles = []
        for ref in body.records:
            kind, key = _resolve_ref(ref)
            sel = body.selection.get(_sel_key(kind, key), body.selection.get(_sel_key(ref.kind, key)))
            bundles.append(record_bundle(conn, kind, key, ref.version,
                                         set(sel) if sel is not None else None))
        if any(not b["selection"] for b in bundles):
            raise HTTPException(422, "Select material for each record.")
        trows = []
        for tid in body.targets:
            row = conn.execute("SELECT * FROM knowledge_targets WHERE id=?", (str(tid),)).fetchone()
            if not row:
                raise HTTPException(404, "Archive destination not found.")
            row = dict(row)
            if row["status"] != "active":
                raise HTTPException(409, "Destination revoked. Choose another destination.")
            authority.target_roles(conn, row, ids)
            trows.append(row)
        if body.previewHash != _preview_hash(bundles, trows, ids):
            raise HTTPException(409, "Records, selection or destination changed. Refresh the preview.")
        job_id, _ = queue_sends(conn, ids, bundles, trows, device_id=device_id)
        result = job_view(conn, required(conn, "knowledge_jobs", job_id))
    worker.wake.set()
    return result


def queue_sends(conn, ids, bundles, trows, *, device_id, origin="manual"):
    """Freeze exactly the approved bytes. The write transaction serializes send-key deduplication."""
    send_keys = [_send_key(ids, b, t) for b in bundles for t in trows]
    fingerprint = signature({"library": ids["libraryId"],
                             "instance": ids["serverInstanceId"],
                             "send_keys": sorted(send_keys)})
    old = conn.execute("SELECT * FROM knowledge_jobs WHERE fingerprint=?", (fingerprint,)).fetchone()
    job_id = old["id"] if old else str(uuid4())
    if not old:
        conn.execute("INSERT INTO knowledge_jobs VALUES(?,?,?,?)",
                 (job_id, fingerprint,
                  pack({"send_keys": send_keys,
                        "records": [b["ref"] for b in bundles],
                        "targets": [t["id"] for t in trows]}), stamp()))
    operations = []
    for selected in bundles:
        for target in trows:
            key = _send_key(ids, selected, target)
            existing = conn.execute("SELECT * FROM knowledge_operations WHERE send_key=?", (key,)).fetchone()
            if existing:
                if (origin == "manual" and existing["origin"] != "manual" and existing["status"] != "succeeded"
                        and authority.active(conn, existing["requester_device"])):
                    from .auto_archive import adopt_operation
                    adopt_operation(conn, existing, device_id, "manual", "manual_confirmation")
                operations.append(existing["id"])
                continue
            # Only selected content is persisted in the outbound operation.
            bundle = {k: v for k, v in selected.items() if k != "parts"}
            bundle["marker"] = selected["marker"] + "-" + key
            cfg = json.loads(target["config"])
            registrar, executor = authority.target_roles(conn, target, ids)
            op_id = str(uuid4())
            if target["kind"] == "obsidian":
                name = obsidian.note_name(bundle["title"], bundle["ref"]["id"])
                payload = {"note_name": name,
                           "note_path": obsidian.note_path(op_id, name),
                           "markdown": obsidian.markdown(bundle, op_id),
                           "attachments": obsidian.attachment_manifest(bundle, op_id),
                           "marker": bundle["marker"], "bundle": bundle,
                           "target_revision": target["revision"]}
            else:
                payload = {"bundle": bundle, "marker": bundle["marker"],
                           "target_revision": target["revision"],
                           "on_new_version": cfg.get("on_new_version", "new_page")}
            conn.execute(
                """INSERT INTO knowledge_operations
                   (id,job,send_key,record_kind,record_id,record_version,manifest_version,
                    target,target_revision,library,instance,device,requester_device,registrar_device,executor_device,origin,authority_version,status,phase,marker,
                    selection,payload,created,updated)
                   VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,'pending','prepared',?,?,?,?,?)""",
                (op_id, job_id, key, bundle["ref"]["kind"], bundle["ref"]["id"],
                 bundle["ref"]["version"], bundle["ref"]["manifest_version"],
                 target["id"], target["revision"],
                 ids["libraryId"], ids["serverInstanceId"],
                 registrar, device_id, registrar, executor, origin,
                 bundle["marker"], pack(bundle["selection"]), pack(payload),
                 stamp(), stamp()))
            authority.record_grant(conn, op_id, "confirmed" if origin == "manual" else "automatic_rule")
            operations.append(op_id)
            if target["kind"] == "obsidian":
                conn.execute("INSERT INTO knowledge_intents VALUES(?,?,?,'pending','',?,?)",
                             (str(uuid4()), op_id, cfg["device"], stamp(), stamp()))
    return job_id, operations


@router.get("/api/knowledge/jobs/{job}")
def job_detail(job: UUID):
    with db() as conn:
        return job_view(conn, required(conn, "knowledge_jobs", job))


@router.get("/api/knowledge/operations/{op}")
def operation_detail(op: UUID):
    with db() as conn:
        row = conn.execute("""SELECT o.*, t.display AS target_display, t.kind AS target_kind
                              FROM knowledge_operations o JOIN knowledge_targets t ON t.id=o.target
                              WHERE o.id=?""", (str(op),)).fetchone()
        if not row:
            raise HTTPException(404, "Archive job not found.")
        return operation_view(dict(row), conn)


@router.get("/api/knowledge/records/{kind}/{key}/receipts")
def record_receipts(kind: str, key: UUID):
    normalized = KINDS.get(kind.lower())
    if not normalized:
        raise HTTPException(422, "Invalid record type.")
    with db() as conn:
        ops = rows(conn, """SELECT o.*, t.display AS target_display, t.kind AS target_kind
                            FROM knowledge_operations o JOIN knowledge_targets t ON t.id=o.target
                            WHERE o.record_kind=? AND o.record_id=? ORDER BY o.created""",
                   (normalized, str(key)))
        return [operation_view(o, conn) for o in ops]


class Retry(BaseModel):
    confirm_uncertain: bool = False


@router.post("/api/knowledge/operations/{op}/retry")
def retry(op: UUID, body: Retry, request: Request):
    """Only the failed/uncertain side is retried — other targets keep their
    receipts. A target revision bump blocks the old send until re-previewed."""
    device = _device(request)
    with db(write=True) as conn:
        row = conn.execute("SELECT o.*, t.status AS target_status, t.revision, t.kind AS tkind "
                           "FROM knowledge_operations o JOIN knowledge_targets t ON t.id=o.target "
                           "WHERE o.id=?", (str(op),)).fetchone()
        if not row:
            raise HTTPException(404, "Archive job not found.")
        row = dict(row)
        if row["status"] not in ("failed", "uncertain"):
            raise HTTPException(409, "Only failed or uncertain operations can be retried.")
        authority.check(conn, row)
        if row["target_status"] != "active":
            raise HTTPException(409, "Destination revoked. Choose another destination.")
        if row["revision"] != row["target_revision"]:
            raise HTTPException(409, "Destination changed. Review the preview again.")
        phase = "reconciling" if row["tkind"] == "notion" and row["status"] == "uncertain" else row["phase"]
        conn.execute("""UPDATE knowledge_operations SET status='pending',phase=?,detail='',updated=?
                        WHERE id=? AND status IN ('failed','uncertain')""",
                     (phase, stamp(), str(op)))
        if row["tkind"] == "obsidian":
            conn.execute("""UPDATE knowledge_intents SET status='pending',detail='',updated=?
                            WHERE operation=?""", (stamp(), str(op)))
    worker.wake.set()
    return {"status": "pending"}


@router.post("/api/knowledge/operations/{op}/verify")
def verify_archive(op: UUID):
    with db(write=True) as conn:
        authority.check(conn, required(conn, "knowledge_operations", str(op)))
        changed = conn.execute("""UPDATE knowledge_operations SET status='pending',phase='reconciling',updated=?
                    WHERE id=? AND status='succeeded' AND remote_ref IS NOT NULL AND target IN
                    (SELECT t.id FROM knowledge_targets t WHERE t.kind='notion' AND t.status='active'
                     AND t.revision=knowledge_operations.target_revision)""", (stamp(), str(op))).rowcount
        if not changed:
            raise HTTPException(409, "Cannot verify this receipt again right now.")
    worker.wake.set()
    return {"status": "pending"}


class Bind(BaseModel):
    page_id: str = Field(min_length=8, max_length=64)


@router.post("/api/knowledge/operations/{op}/bind")
def bind_page(op: UUID, body: Bind, request: Request):
    """Manually attach a page that already exists in the target. Only allowed
    for uncertain Notion sends without a remote ref; the next run verifies the
    bound page read-only — it never creates or overwrites anything."""
    _device(request)
    try:
        page_id = str(UUID(body.page_id))
    except ValueError:
        raise HTTPException(422, "Invalid page ID.")
    with db(write=True) as conn:
        row = conn.execute("""SELECT o.*, t.kind AS tkind FROM knowledge_operations o
                              JOIN knowledge_targets t ON t.id=o.target WHERE o.id=?""",
                           (str(op),)).fetchone()
        if not row:
            raise HTTPException(404, "Archive job not found.")
        row = dict(row)
        authority.check(conn, row)
        if row["tkind"] != "notion" or row["status"] != "uncertain":
            raise HTTPException(409, "Only an uncertain Notion operation can be linked to an existing page.")
        conn.execute("""UPDATE knowledge_operations SET status='pending',phase='created',
                        remote_ref=?,detail='',updated=? WHERE id=?""",
                     (page_id, stamp(), str(op)))
    worker.wake.set()
    return {"status": "pending", "remote_ref": page_id}


class Reauthorize(BaseModel):
    confirm: bool
    previewHash: str = Field(pattern="^[0-9a-f]{64}$")


@router.post("/api/knowledge/operations/{op}/reauthorize")
def reauthorize(op: UUID, body: Reauthorize, request: Request):
    """A fresh preview and an explicit grant may resume the same operation, including old pending rows."""
    if not body.confirm:
        raise HTTPException(422, "Confirm material and destination before renewing access.")
    requester = _device(request)["id"]
    with db(write=True) as conn:
        ids = _ids(conn)
        row = required(conn, "knowledge_operations", str(op))
        target = required(conn, "knowledge_targets", row["target"])
        if (target["status"] != "active" or target["revision"] != row["target_revision"]
                or row["library"] != ids["libraryId"] or row["instance"] != ids["serverInstanceId"]):
            raise HTTPException(409, "Destination, library or authorization changed. Select again.")
        if not authority.active(conn, requester):
            raise HTTPException(401, "This device lost access.")
        registrar, executor = authority.target_roles(conn, target, ids)
        selection = set(json.loads(row["selection"]))
        bundle = record_bundle(conn, row["record_kind"], row["record_id"], row["record_version"], selection)
        if (not selection or _preview_hash([bundle], [target], ids) != body.previewHash
                or _send_key(ids, bundle, target) != row["send_key"]):
            raise HTTPException(409, "Selection changed. Keep the previous receipt and create a new preview.")
        if authority.active(conn, row["requester_device"]):
            if row["requester_device"] != requester:
                raise HTTPException(409, "The original requesting device still has access.")
            return operation_view(row, conn)
        done = row["status"] == "succeeded"
        phase = "reconciling" if target["kind"] == "notion" and authority.could_have_published(row) else row["phase"]
        authority.record_grant(conn, str(op), "previous" if row["requester_device"] else "legacy_unknown")
        conn.execute("""UPDATE knowledge_operations SET requester_device=?,registrar_device=?,executor_device=?,origin='manual',
            authority_version=authority_version+1,status=?,phase=?,detail='',updated=? WHERE id=?""",
            (requester, registrar, executor, "succeeded" if done else "pending", phase, stamp(), str(op)))
        authority.record_grant(conn, str(op), "explicit_reauthorization")
        if executor and not done:
            conn.execute("UPDATE knowledge_intents SET status='pending',detail='',updated=? WHERE operation=? AND device=?",
                         (stamp(), str(op), executor))
        answer = operation_view(required(conn, "knowledge_operations", str(op)), conn)
    worker.wake.set()
    return answer


# ---------------------------------------------------------------------------
# Obsidian device task channel (Mac claims work bound to its paired identity)
# ---------------------------------------------------------------------------

def _intent_query():
    return """SELECT o.*, i.id AS intent_id, i.status AS intent_status, i.device AS intent_device,
                     t.config AS target_config, t.revision AS live_revision, t.status AS target_status,
                     t.kind AS target_kind, t.display AS target_display
              FROM knowledge_operations o
              JOIN knowledge_intents i ON i.operation=o.id
              JOIN knowledge_targets t ON t.id=o.target"""


def _task_view(conn, row, ids):
    cfg = json.loads(row["target_config"])
    payload = json.loads(row["payload"])
    bundle = payload["bundle"]
    record = dict(bundle["ref"])
    return {"id": row["id"], "marker": row["marker"], "intent": row["intent_status"],
            "note_name": payload["note_name"], "note_path": payload["note_path"],
            "directory": obsidian.operation_dir(row["id"]),
            "markdown": payload["markdown"],
            "attachments": payload["attachments"],
            "record": record,
            "target": row["target"], "vault": cfg["vault"],
            "subdir": cfg.get("subdir") or "",
            "revision": row["target_revision"], "live_revision": row["live_revision"],
            "libraryId": ids["libraryId"], "serverInstanceId": ids["serverInstanceId"],
            "device": row["intent_device"]}


@router.get("/api/knowledge/tasks")
def pending_tasks(request: Request):
    device = _device(request)
    with db() as conn:
        ids = _ids(conn)
        found = rows(conn, _intent_query() + """
                    WHERE i.device=? AND i.status IN ('pending','claimed')
                      AND o.status IN ('pending','running') AND t.status='active' AND o.target_revision=t.revision
                    ORDER BY o.created""", (device["id"],))
        result = []
        for row in found:
            try:
                authority.check(conn, row)
            except HTTPException:
                continue
            result.append(_task_view(conn, row, ids))
        return result


class Binding(BaseModel):
    target: UUID
    vault: str = Field(min_length=8, max_length=64)
    revision: int = Field(ge=1)
    libraryId: str = Field(min_length=1, max_length=64)
    serverInstanceId: str = Field(min_length=1, max_length=64)
    device: str = Field(min_length=1, max_length=64)


def _check_binding(conn, row, body: Binding, device, ids):
    """Cross-check the caller's claimed binding with the operation's current
    target before any write/readback is accepted. A stale revision, a
    different vault, a foreign device or a library switch all fail."""
    authority.check(conn, row)
    cfg = json.loads(row["target_config"])
    problems = []
    if str(body.target) != row["target"]:
        problems.append("Destination mismatch")
    if body.vault != cfg["vault"]:
        problems.append("Vault mismatch")
    if body.revision != row["target_revision"] or body.revision != row["live_revision"]:
        problems.append("Destination revision mismatch")
    if body.libraryId != ids["libraryId"] or body.serverInstanceId != ids["serverInstanceId"]:
        problems.append("Library or instance mismatch")
    if body.device != device["id"] or row["intent_device"] != device["id"] or row["executor_device"] != device["id"]:
        problems.append("Device mismatch")
    if row["target_status"] != "active" or row["library"] != ids["libraryId"] or row["instance"] != ids["serverInstanceId"]:
        problems.append("Destination revoked")
    if problems:
        raise HTTPException(409, "Could not verify association: " + "、".join(problems))


def _binding_view(row, cfg, ids):
    return {"target": row["target"], "vault": cfg["vault"],
            "subdir": cfg.get("subdir") or "",
            "revision": row["target_revision"],
            "libraryId": ids["libraryId"], "serverInstanceId": ids["serverInstanceId"],
            "device": row["intent_device"]}


def _task_row(conn, op, device_id):
    row = conn.execute(_intent_query() + " WHERE o.id=?", (str(op),)).fetchone()
    if not row or row["intent_device"] != device_id:
        raise HTTPException(404, "This job belongs to another device.")
    return dict(row)


@router.get("/api/knowledge/tasks/{op}/files/{digest}")
def task_file(op: UUID, digest: str, request: Request):
    device = _device(request)["id"]
    def check():
        with db() as conn:
            row = _task_row(conn, op, device)
            authority.check(conn, row)
            if (row["executor_device"] != device or row["intent_status"] != "claimed" or row["status"] != "running"
                    or not any(a["digest"] == digest for a in json.loads(row["payload"])["attachments"])):
                raise HTTPException(409, "This task cannot access that original.")
    check()
    def stream():
        with read_original(digest) as src:
            while data := src.read(256 * 1024):
                check()
                yield data
    return StreamingResponse(stream(), media_type="application/octet-stream", headers={"Cache-Control": "no-store"})


@router.post("/api/knowledge/tasks/{op}/claim")
def claim_task(op: UUID, body: Binding, request: Request):
    device = _device(request)
    with db(write=True) as conn:
        ids = _ids(conn)
        row = _task_row(conn, op, device["id"])
        if row["status"] not in ("pending", "running"):
            raise HTTPException(409, "The job has finished.")
        if row["intent_status"] in ("done", "failed", "rejected"):
            raise HTTPException(409, "The job has finished.")
        _check_binding(conn, row, body, device, ids)
        claimed = conn.execute("""UPDATE knowledge_intents SET status='claimed',updated=?
                                  WHERE id=? AND status='pending'""",
                               (stamp(), row["intent_id"])).rowcount
        conn.execute("""UPDATE knowledge_operations SET status='running',updated=?
                        WHERE id=? AND status='pending'""", (stamp(), str(op)))
        out = _binding_view(row, json.loads(row["target_config"]), ids)
        out["claimed"] = True
        out["idempotent"] = not claimed
        return out


class ReceiptFile(BaseModel):
    digest: str = Field(min_length=64, max_length=64)
    path: str = Field(min_length=1, max_length=500)
    sha256: str = Field(min_length=64, max_length=64)


class ReceiptNote(BaseModel):
    path: str = Field(min_length=1, max_length=500)
    sha256: str = Field(min_length=64, max_length=64)


class ObsidianReceipt(Binding):
    note: ReceiptNote
    files: list[ReceiptFile] = Field(default_factory=list)


@router.post("/api/knowledge/tasks/{op}/receipt")
def task_receipt(op: UUID, body: ObsidianReceipt, request: Request):
    device = _device(request)
    with db(write=True) as conn:
        ids = _ids(conn)
        row = _task_row(conn, op, device["id"])
        cfg = json.loads(row["target_config"])
        _check_binding(conn, row, body, device, ids)
        if row["status"] == "succeeded":
            # A verified receipt is final and stable: same binding in, same
            # stored receipt out — never rewritten or double-counted.
            return operation_view(dict(row))
        if row["intent_status"] != "claimed" or row["status"] != "running":
            raise HTTPException(409, "Claim this task with an authorized device before submitting a receipt.")
        payload = json.loads(row["payload"])
        problems = obsidian.verify_receipt(
            payload, {"note": body.note.model_dump(),
                      "files": [f.model_dump() for f in body.files]},
            subdir=cfg.get("subdir") or "")
        state = "succeeded" if not problems else "failed"
        detail = "" if not problems else "；".join(problems)
        receipt = {"note": body.note.model_dump(),
                   "files": [f.model_dump() for f in body.files],
                   "verified": not problems, "at": stamp()}
        conn.execute("""UPDATE knowledge_operations SET status=?,phase='verified',
                        remote_ref=?,receipt=?,detail=?,updated=? WHERE id=?""",
                     (state, body.note.path, pack(receipt), detail, stamp(), str(op)))
        conn.execute("""UPDATE knowledge_intents SET status=?,detail=?,updated=? WHERE id=?""",
                     ("done" if not problems else "failed", detail, stamp(), row["intent_id"]))
        if problems and row["origin"] != "manual":
            from .auto_archive import hold_failed_rule
            hold_failed_rule(conn, str(op), row["authority_version"])
        out = operation_view(dict(conn.execute(
            """SELECT o.*, t.display AS target_display, t.kind AS target_kind
               FROM knowledge_operations o JOIN knowledge_targets t ON t.id=o.target
               WHERE o.id=?""", (str(op),)).fetchone()))
        out.update(_binding_view(row, cfg, ids))
        return out


class Reject(Binding):
    reason: str = Field(min_length=1, max_length=300)


@router.post("/api/knowledge/tasks/{op}/reject")
def reject_task(op: UUID, body: Reject, request: Request):
    device = _device(request)
    with db(write=True) as conn:
        ids = _ids(conn)
        row = _task_row(conn, op, device["id"])
        if row["status"] == "succeeded":
            raise HTTPException(409, "Completed tasks cannot be returned.")
        _check_binding(conn, row, body, device, ids)
        conn.execute("""UPDATE knowledge_operations SET status='failed',detail=?,updated=?
                        WHERE id=? AND status IN ('pending','running')""",
                     (body.reason, stamp(), str(op)))
        conn.execute("""UPDATE knowledge_intents SET status='rejected',detail=?,updated=? WHERE id=?""",
                     (body.reason, stamp(), row["intent_id"]))
        if row["origin"] != "manual":
            from .auto_archive import hold_failed_rule
            hold_failed_rule(conn, str(op), row["authority_version"])
    return {"rejected": True}


@router.get("/api/knowledge/intents")
def intents(request: Request):
    device = _device(request)
    with db() as conn:
        return rows(conn, """SELECT i.id, i.operation, i.device, i.status, i.detail, i.created,
                        o.record_kind, o.record_id, o.marker FROM knowledge_intents i
                        JOIN knowledge_operations o ON o.id=i.operation
                        WHERE i.device=? ORDER BY i.created DESC LIMIT 200""",
                    (device["id"],))


# ---------------------------------------------------------------------------
# worker: notion ops execute here; obsidian ops wait for the owning Mac
# ---------------------------------------------------------------------------

class Worker:
    def __init__(self):
        self.wake = threading.Event()
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True, name="knowledge-archive")

    def _restart_guard(self):
        """Single-transaction restart accounting: anything mid-flight becomes
        uncertain so a human reconciles the target — never auto-recreated."""
        with db(write=True) as conn:
            conn.execute("""UPDATE knowledge_operations SET status='uncertain',
                            detail='Service restarted. Verify the destination.',updated=?
                            WHERE status='running' AND target IN
                              (SELECT id FROM knowledge_targets WHERE kind='notion')""",
                         (stamp(),))
            from .auto_archive import hold_failed_rule
            for op in rows(conn, """SELECT id,authority_version FROM knowledge_operations
                WHERE origin<>'manual' AND status='uncertain' AND detail='Service restarted. Verify the destination.'"""):
                hold_failed_rule(conn, op["id"], op["authority_version"])

    def _claim(self):
        """Atomic claim: select + mark running inside one write transaction,
        re-checking target status so revoked/rebound targets never execute."""
        with db(write=True) as conn:
            common = """SELECT o.* FROM knowledge_operations o JOIN knowledge_targets t ON t.id=o.target
                WHERE o.status='pending' AND t.kind='notion' AND t.status='active' AND t.revision=o.target_revision"""
            order = " ORDER BY o.created LIMIT 1"
            row = conn.execute(common + " AND o.origin='manual'" + order).fetchone()
            if not row:
                from .auto_archive import ready
                if ready:
                    row = conn.execute(common + """ AND o.origin<>'manual' AND EXISTS (SELECT 1 FROM auto_rules r
                        WHERE r.id=o.origin AND r.status='enabled' AND r.library=o.library AND r.instance=o.instance)"""
                        + order).fetchone()
            if not row:
                return None
            try:
                authority.check(conn, row)
            except HTTPException as error:
                conn.execute("UPDATE knowledge_operations SET status=?,detail=?,updated=? WHERE id=?",
                             ("uncertain" if authority.could_have_published(row) else "failed",
                              error.detail, stamp(), row["id"]))
                return None
            changed = conn.execute(
                """UPDATE knowledge_operations SET status='running',
                   attempt=attempt+1,updated=? WHERE id=? AND status='pending'""",
                (stamp(), row["id"])).rowcount
            return dict(row) if changed else None

    def run(self):
        # One executor per library, including deployments with multiple FastAPI processes.
        # A new process may reconcile abandoned work only after taking over this lock.
        with (DATA / ".knowledge-worker.lock").open("a") as handle:
            while not self.stop.is_set():
                try:
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    self.stop.wait(1)
            if not self.stop.is_set():
                self._serve()

    def _serve(self):
        try:
            self._restart_guard()
        except sqlite3.Error:
            pass
        while not self.stop.is_set():
            try:
                if self.stop.is_set():
                    return
                op = None
                try:
                    op = self._claim()
                except sqlite3.Error:
                    LOG.exception("Could not claim an archive task.")
                if not op:
                    # Re-check after clearing the flag: a wake fired between
                    # the first claim and clear() still forces another pass,
                    # so pending work can never sit unnoticed for a timeout.
                    self.wake.clear()
                    try:
                        op = self._claim()
                    except sqlite3.Error:
                        op = None
                    if not op:
                        self.wake.wait(timeout=15)
                        continue
                try:
                    knowledge_notion_run.execute(op)
                except Exception:
                    LOG.exception("Archive task failed.")
                    with db(write=True) as conn:
                        conn.execute("""UPDATE knowledge_operations SET status=CASE WHEN phase IN ('creating','created','verifying','reconciling') THEN 'uncertain' ELSE 'failed' END,
                                        detail='Internal archive error',updated=? WHERE id=? AND authority_version=? AND status='running'""",
                                     (stamp(), op["id"], op["authority_version"]))
                        if op["origin"] != "manual":
                            from .auto_archive import hold_failed_rule
                            hold_failed_rule(conn, op["id"], op["authority_version"])
            except Exception:
                LOG.exception("Background archiving failed.")
                self.stop.wait(1)


worker = Worker()


def _persist(op_id, authority_version, **fields):
    cols = ",".join(k + "=?" for k in fields)
    with db(write=True) as conn:
        conn.execute(f"UPDATE knowledge_operations SET {cols},updated=? WHERE id=? AND authority_version=? AND status='running'",
                     (*fields.values(), stamp(), op_id, authority_version))
