import hashlib
import json
from datetime import datetime, timezone
from typing import Literal
from urllib.parse import urlsplit
from uuid import UUID

from fastapi import HTTPException
from pydantic import BaseModel, Field
from .schema import FIELDS
from .store import required, rows

Table = Literal["captures", "thoughts", "cards"]

DraftKind = Literal["captures", "thoughts", "cards", "items"]


class Ref(BaseModel):
    kind: Table
    id: UUID


class DraftRef(BaseModel):
    """Draft input reference. `parts` limits a unified item to the explicitly
    chosen part ids of its current committed version; None selects the
    readable text/link parts only, keeping photo/PDF/file originals out."""
    kind: DraftKind
    id: UUID
    parts: list[UUID] | None = Field(default=None, max_length=40)


class MaterialScope(BaseModel, extra="forbid"):
    related_thoughts: bool = False
    ocr: bool = False
    personal_clues: bool = False
    supplements: bool = False


def stamp():
    return datetime.now(timezone.utc).isoformat()


def validate_url(value):
    try:
        parts = urlsplit(value or "")
        if parts.scheme in ("https", "http") and parts.hostname and not (parts.username or parts.password):
            _ = parts.port
            return
    except ValueError:
        pass
    raise HTTPException(422, "Enter a full HTTP or HTTPS URL.")


def pack(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def signature(value):
    return hashlib.sha256(pack(value).encode()).hexdigest()


def visible(conn, table, key):
    if table not in FIELDS:
        raise HTTPException(422, "Invalid record type.")
    item = required(conn, table, key)
    if item["deleted"]:
        raise HTTPException(410, "Record moved to Recently Deleted.")
    return item


def snapshot(conn, selection):
    result = []
    for item in selection:
        kind, key = item["kind"], str(item["id"])
        data = visible(conn, kind, key)
        sources = []
        thoughts = []
        attachments = None
        if kind == "items":
            version = conn.execute(
                "SELECT MAX(version) FROM item_versions WHERE item_id=?", (key,)
            ).fetchone()[0]
            if version is None:
                raise HTTPException(404, "Record has not been committed yet.")
            wanted = item.get("parts")
            if wanted is None:
                sources = rows(
                    conn,
                    """SELECT * FROM item_parts WHERE item_id=? AND version=?
                       AND kind IN ('text','link') ORDER BY position""",
                    (key, version),
                )
            else:
                chosen = []
                for part_id in wanted:
                    part = conn.execute(
                        "SELECT * FROM item_parts WHERE id=? AND item_id=? AND version=?",
                        (str(part_id), key, version),
                    ).fetchone()
                    if part is None:
                        raise HTTPException(404, "The selected part does not exist in this version.")
                    chosen.append(dict(part))
                sources = sorted(chosen, key=lambda part: part["position"])
            attachments = {s["id"]: [] for s in sources}
        elif kind == "cards":
            sources = rows(
                conn,
                "SELECT * FROM captures WHERE card_id=? AND deleted=0 ORDER BY id",
                (key,),
            )
            thoughts = rows(
                conn,
                """SELECT t.* FROM thoughts t LEFT JOIN captures c ON c.id=t.capture_id AND c.deleted=0
                         WHERE t.deleted=0 AND COALESCE(t.card_id,c.card_id)=? ORDER BY t.id""",
                (key,),
            )
        elif kind == "captures":
            sources = [data]
            thoughts = rows(
                conn,
                "SELECT * FROM thoughts WHERE capture_id=? AND deleted=0 ORDER BY id",
                (key,),
            )
        else:
            thoughts = [data]
            if data["capture_id"]:
                sources = rows(
                    conn,
                    "SELECT * FROM captures WHERE id=? AND deleted=0",
                    (data["capture_id"],),
                )
        if attachments is None:
            attachments = {
                s["id"]: rows(
                    conn,
                    "SELECT * FROM materials WHERE capture_id=? ORDER BY created_at,id",
                    (s["id"],),
                )
                for s in sources
            }
        result.append(
            {
                "kind": kind,
                "item": data,
                "sources": sources,
                "thoughts": thoughts,
                "materials": attachments,
            }
        )
    return result


def draft_snapshot(conn, selection, scope):
    groups = snapshot(conn, selection)
    for group in groups:
        if group["kind"] == "items":
            # Freeze an allowlist. Operational metadata and retrieved article bodies
            # are not an implicit addition to a selected URL or a selected filename.
            item_fields = ["id", "source", "captured_at", "version"]
            part_fields = ["id", "kind", "version", "position", "text", "url", "filename"]
            if scope.personal_clues:
                item_fields.extend(["clue", "tags"])
            if scope.ocr:
                part_fields.extend(["ocr_text", "candidate"])
            group["item"] = {k: group["item"][k] for k in item_fields}
            group["sources"] = [{k: row[k] for k in part_fields if row.get(k) is not None}
                                for row in group["sources"]]
            if not group["sources"]:
                raise HTTPException(422, "Select at least one source.")
        if not scope.related_thoughts and group["kind"] != "thoughts":
            group["thoughts"] = []
        if not scope.supplements:
            group["materials"] = {key: [] for key in group["materials"]}
        material_rows = [row for materials in group["materials"].values() for row in materials]
        for row in [group["item"], *group["sources"], *group["thoughts"], *material_rows]:
            if row.get("filename"):
                # Older importers may have stored a local path in display filename metadata.
                row["filename"] = row["filename"].replace("\\", "/").rsplit("/", 1)[-1]
            if not scope.ocr:
                row.pop("ocr_text", None)
                row.pop("candidate", None)
            if not scope.personal_clues:
                row.pop("clue", None)
                row.pop("tags", None)
            if not scope.supplements:
                row.pop("annotation", None)
    return groups


def source_limits(groups, scope=None):
    """Describe link coverage from the frozen input, even if extraction later succeeds."""
    limits = {}
    for group in groups:
        for source in group["sources"]:
            status = source.get("content_status")
            if status is None:
                # Unified item link parts report fetch_status instead.
                status = source.get("fetch_status")
            if source["kind"] != "link" or status == "available":
                continue
            partial = source.get("original_text") or source.get("fetch_text")
            reason = "Only partial text was available" if partial else "Page content unavailable"
            limits[source["id"]] = reason + (". This draft uses only the selected material." if scope is not None
                                             else ". This draft uses only the saved source, clues and additional material.")
    return limits


def draft_source_list(groups):
    def describe(kind, item):
        fields = {
            "cards": ("title",),
            "thoughts": ("edited_text", "text"),
            "captures": ("caption", "candidate", "filename", "original_text", "url"),
            "items": ("note", "clue", "category", "source"),
            "item_parts": ("text", "fetch_text", "candidate", "filename", "url"),
        }[kind]
        name = next((item[f].strip() for f in fields if item.get(f) and item[f].strip()), "")
        return {
            "kind": kind, "id": item["id"], "version": item["version"],
            "name": " ".join(name.split())[:100] or item.get("source") or "Untitled record",
            "origin": item.get("source"), "digest": item.get("digest"), "url": item.get("url"),
        }

    return [{
        "item": describe(group["kind"], group["item"]),
        "sources": [
            describe("item_parts" if group["kind"] == "items" else "captures", source)
            for source in group["sources"]
        ],
        "thought_count": len(group["thoughts"]),
        "materials": [
            {"id": m["id"], "capture": capture, "kind": m["kind"], "version": m.get("version", 1),
             "name": m.get("filename") or " ".join((m.get("text") or "Additional material").split())[:100],
             "digest": m.get("digest")}
            for capture, materials in group["materials"].items() for m in materials
        ],
    } for group in groups]


def parameters(conn, topic=None, overrides=None):
    base = {"language": "English", "length": "Medium", "angle": ""}
    row = conn.execute("SELECT value FROM metadata WHERE key='preferences'").fetchone()
    if row:
        base.update(json.loads(row[0]))
    topic_version = None
    if topic:
        t = required(conn, "topics", topic)
        base.update(json.loads(t["preset"]))
        topic_version = t["version"]
    base.update(overrides or {})
    return base, topic_version
