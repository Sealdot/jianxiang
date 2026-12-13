"""Unified mixed-item export: explicit selection only, preview then export.

The preview names every committed part — its words, URL, part id and original
file (name + SHA-256) — and seals the selection with a hash; the export verifies
that seal, then writes a zip with a per-part manifest, a readable Records.md and
name-safe original files verified byte-for-byte while streaming. Staged but
uncommitted parts and empty selections never export; legacy record kinds keep
using /api/export.
"""

import re
import tempfile
from pathlib import Path
from uuid import UUID
from urllib.parse import quote
from zipfile import ZipFile, ZIP_DEFLATED

from fastapi import APIRouter, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field
from starlette.background import BackgroundTask

from .content import pack, signature, stamp, visible
from .items import committed_version, current_parts
from .schema import VERSION, identity
from .store import StorageLayoutError, db, original_path, read_original, stream_digest

router = APIRouter()

PART_LABEL = {"text": "Text", "link": "Link", "image": "Image", "pdf": "PDF", "file": "File"}


class ItemRef(BaseModel):
    kind: str
    id: UUID


class MixedPreview(BaseModel):
    items: list[ItemRef] = Field(min_length=1, max_length=250)


class MixedExport(MixedPreview):
    originals: list[UUID] = Field(default_factory=list, max_length=25000)
    previewHash: str


def selected_ids(refs):
    keys, seen = [], set()
    for ref in refs:
        if ref.kind != "items":
            raise HTTPException(422, "Use Markdown export for legacy records.")
        key = str(ref.id)
        if key not in seen:
            seen.add(key)
            keys.append(key)
    return keys


def original_available(digest):
    try:
        return bool(digest) and original_path(digest).is_file()
    except StorageLayoutError:
        return False


def item_title(item, parts):
    first = parts[0] if parts else {}
    return ((first.get("text") or first.get("url") or first.get("filename") or "").strip()
            or "Mixed item " + item["id"][:8])[:80]


def collect(conn, refs):
    """Committed parts only — staging rows and empty selections never leak in."""
    items = []
    for key in selected_ids(refs):
        item = visible(conn, "items", key)
        parts = []
        for p in current_parts(conn, key):
            parts.append({
                "id": p["id"], "kind": p["kind"], "position": p["position"],
                "text": p["text"], "url": p["url"], "digest": p["digest"],
                "filename": p["filename"], "mime": p["mime"], "size": p["size"],
                # A failed recognition may change SQL NULL to an empty string.
                # Only actual derived content changes the material the user previewed.
                "ocr_text": p["ocr_text"] or None, "candidate": p["candidate"] or None,
                "available": original_available(p["digest"]),
            })
        items.append({
            "id": item["id"], "version": item["version"], "source": item["source"],
            "captured_at": item["captured_at"], "manifest_hash": item["manifest_hash"],
            "title": item_title(item, parts), "parts": parts,
        })
    return items


def preview_hash(items, scope):
    return signature({"scope":scope, "items":items})


def safe_name(filename):
    name = (filename or "Original").replace("\\", "/").rsplit("/", 1)[-1]
    name = re.sub(r'[\x00-\x1f:*?"<>|]', "_", name).strip(" .")
    return name[:120] or "Original"


def member_path(part):
    return "files/" + part["id"] + "-" + safe_name(part["filename"])


@router.post("/api/items/export/preview")
def mixed_preview(body: MixedPreview):
    with db() as conn:
        items = collect(conn, body.items)
        return {
            "selected": [{"kind": "items", "id": i["id"]} for i in items],
            "items": items,
            "previewHash": preview_hash(items, identity(conn)),
            **identity(conn),
        }


@router.post("/api/items/export")
def mixed_export(body: MixedExport):
    with tempfile.NamedTemporaryFile(suffix=".zip", delete=False) as f:
        target = Path(f.name)
    try:
        with db() as conn:
            items = collect(conn, body.items)
            if preview_hash(items, identity(conn)) != body.previewHash:
                raise HTTPException(409, "The record or original changed. Refresh the preview before exporting.")
            digested = {p["id"]: (i, p) for i in items for p in i["parts"] if p["digest"]}
            wanted = {str(p) for p in body.originals}
            if not wanted <= set(digested):
                raise HTTPException(422, "A selected original does not belong to this record.")
            manifest = {
                "schemaVersion": VERSION,
                **identity(conn),
                "created": stamp(),
                "selection": [{"kind": "items", "id": i["id"]} for i in items],
                "items": [],
                "files": [],
            }
            lines = ["# Jianxiang export", ""]
            with ZipFile(target, "w", ZIP_DEFLATED) as out:
                for item in items:
                    lines += [
                        "## " + item["title"].splitlines()[0],
                        "",
                        f"ID {item['id']} · Version {item['version']} · "
                        f"Source {item['source']} · {item['captured_at']}",
                    ]
                    entry = {
                        "id": item["id"], "version": item["version"],
                        "source": item["source"], "captured_at": item["captured_at"],
                        "manifest_hash": item["manifest_hash"], "parts": [],
                    }
                    for part in item["parts"]:
                        record = {k: part[k] for k in (
                            "id", "kind", "position", "text", "url", "digest",
                            "filename", "mime", "size", "ocr_text", "candidate")}
                        entry["parts"].append(record)
                        label = PART_LABEL.get(part["kind"], part["kind"])
                        lines += ["", f"### Part {part['id']} · {label}"]
                        if part["text"]:
                            lines += ["", part["text"]]
                        if part["url"]:
                            lines += ["", "Original URL " + part["url"]]
                        if part["digest"]:
                            lines += [
                                "",
                                f"{part['filename'] or 'Original'} · {part['mime'] or 'Unknown type'}"
                                f" · SHA-256 {part['digest']}",
                            ]
                            if part["id"] in wanted:
                                path = member_path(part)
                                with read_original(part["digest"]) as src, \
                                        out.open(path, "w") as dst:
                                    if stream_digest(src, dst) != part["digest"]:
                                        raise HTTPException(422, "Original verification failed for " + part["digest"])
                                record["path"] = path
                                manifest["files"].append({
                                    "item": item["id"], "part": part["id"], "path": path,
                                    "filename": part["filename"], "digest": part["digest"],
                                    "sha256": part["digest"], "mime": part["mime"],
                                    "size": part["size"],
                                })
                                lines += ["", "[Open original](" + quote(path, safe="/") + ")"]
                            else:
                                lines += ["", "Original omitted from this export"]
                        if part["ocr_text"]:
                            lines += ["", "Recognized text " + part["ocr_text"]]
                        if part["candidate"]:
                            lines += ["", "Suggested book title " + part["candidate"]]
                    manifest["items"].append(entry)
                out.writestr("Records.md", "\n".join(lines))
                out.writestr("manifest.json", pack(manifest))
        return FileResponse(
            target,
            media_type="application/zip",
            filename="jianxiang-items.zip",
            background=BackgroundTask(target.unlink, missing_ok=True),
        )
    except Exception:
        target.unlink(missing_ok=True)
        raise
