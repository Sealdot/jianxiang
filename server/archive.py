"""A consistent SQLite snapshot refers to immutable, content-addressed originals."""

import hashlib
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
from pathlib import Path
from uuid import uuid4
from zipfile import ZipFile, ZIP_DEFLATED

from fastapi import APIRouter, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field
from starlette.background import BackgroundTask

from . import config
from .content import Ref, draft_source_list, pack, signature, snapshot, source_limits, stamp, visible
from .schema import VERSION, identity
from .store import DATA, db, initialize, original_directory, read_original, stream_digest
from .storage_privacy import LIBRARY_NOTICE, private_directory, publish_restored_directory, unused_target, warn_permissions

router = APIRouter()


def file_hash(path):
    with open(path, "rb") as f:
        h = hashlib.sha256()
        while block := f.read(1024 * 1024):
            h.update(block)
        return h.hexdigest()


def add_original(out, digest):
    with read_original(digest) as src, out.open("files/" + digest, "w") as dst:
        if stream_digest(src, dst) != digest:
            raise ValueError("Missing or damaged original " + digest)


class Selection(BaseModel):
    items: list[Ref] = Field(min_length=1, max_length=250)
    previewHash: str | None = Field(default=None, pattern="^[0-9a-f]{64}$")


class ExportPreview(BaseModel):
    items: list[Ref] = Field(min_length=1, max_length=250)
    additional: list[Ref] = Field(default_factory=list, max_length=250)


def unique_refs(refs):
    keys = dict.fromkeys((r.kind, str(r.id)) for r in refs)
    if len(keys) > 250:
        raise HTTPException(422, "Select up to 250 records per export.")
    return [{"kind": k, "id": i} for k, i in keys]


def member_keys(groups):
    keys = set()
    for group in groups:
        keys.add((group["kind"], group["item"]["id"]))
        keys.update(("captures", source["id"]) for source in group["sources"])
        keys.update(("thoughts", thought["id"]) for thought in group["thoughts"])
        keys.update(("materials", material["id"]) for materials in group["materials"].values() for material in materials)
    return keys


def prepare_export_groups(groups, included):
    # The collection query includes foreign keys and legacy importers stored local paths.
    # Keep relationships within the package and the original words as saved by the user.
    for group in groups:
        rows = [group["item"], *group["sources"], *group["thoughts"]]
        rows.extend(m for materials in group["materials"].values() for m in materials)
        for row in rows:
            for field, table in (("card_id", "cards"), ("capture_id", "captures")):
                if row.get(field) and (table, row[field]) not in included:
                    row[field] = None
            if row.get("filename"):
                row["filename"] = row["filename"].replace("\\", "/").rsplit("/", 1)[-1]


def export_groups(conn, selected):
    groups = []
    for ref in selected:
        if ref["kind"] == "thoughts":
            # A note belongs to its parent. Selecting just the note does not select
            # the parent capture, its image, or other contents of the parent card.
            note = visible(conn, "thoughts", ref["id"])
            groups.append({"kind": "thoughts", "item": note, "sources": [], "thoughts": [note], "materials": {}})
        else:
            groups.extend(snapshot(conn, [ref]))
    return groups


def export_plan(conn, selected, base_count=None):
    groups = export_groups(conn, selected)
    included = member_keys(groups)
    base = member_keys(groups[:base_count]) if base_count is not None else None
    drafts, omitted, options = [], 0, set()
    if base is not None:
        for group in groups:
            if group["kind"] == "thoughts":
                for field, parent in (("capture_id", "captures"), ("card_id", "cards")):
                    key = group["item"].get(field)
                    if key and (parent, key) not in base:
                        options.add((parent, key))
    prepare_export_groups(groups, included)
    for row in conn.execute(
        "SELECT id,kind,selection,status,provider,model,input_hash,revision,body,created,params,snapshot "
        "FROM drafts WHERE body<>'' ORDER BY id"
    ):
        requested = {(r["kind"], r["id"]) for r in json.loads(row["selection"])}
        if not requested.intersection(included):
            continue
        frozen = json.loads(row["snapshot"])
        required = requested | member_keys(frozen or [])
        if base is not None and requested.intersection(base) and frozen:
            # Offer the original selectors first. If an old associated record has since
            # detached, it may also need explicit selection before including the draft.
            options.update((requested - base) or (required - base))
            options.update((requested - included) or (required - included))
        if not frozen or not required.issubset(included):
            omitted += 1
            continue
        d = dict(row)
        del d["snapshot"]
        params = json.loads(d["params"])
        prepare_export_groups(frozen, required)
        d.update(params=params, source_limits=source_limits(frozen, params.get("materialScope")), inputs=draft_source_list(frozen))
        drafts.append(d)
    return groups, drafts, omitted, options


def describe_group(group):
    info = draft_source_list([group])[0]
    texts, files = [], []
    item = group["item"]
    records = [item, *group["sources"], *group["thoughts"]]
    if any(record.get("summary") for record in records):
        texts.append("Saved summary")
    if group["thoughts"]:
        texts.append("Original thought")
    if any(t.get("edited_text") for t in group["thoughts"]):
        texts.append("My revision")
    if any(x.get("clue") for x in records):
        texts.append("Personal clue")
    if any(x.get("tags") not in (None, "", "[]", []) for x in records):
        texts.append("Tags")
    for s in group["sources"]:
        if s.get("original_text"):
            texts.append("Page content" if s["kind"] == "link" else "Shared text")
        if s.get("ocr_text"):
            texts.append("Recognized text")
        if s.get("annotation"):
            texts.append("Correction")
        if s.get("digest"):
            files.append({"name": s.get("filename") or s.get("caption") or "Original",
                          "kind": {"image": "Original photo", "video": "Original video"}.get(s["kind"], "Original"),
                          "digest": s["digest"]})
        for m in group["materials"][s["id"]]:
            if m.get("text"):
                texts.append("Additional text")
            if m.get("digest"):
                label = "Additional video" if m["kind"] == "video" else "Additional photo"
                files.append({"name": m.get("filename") or label, "kind": label, "digest": m["digest"]})
    sources = info["sources"] or ([info["item"]] if group["kind"] == "thoughts" else [])
    return {"kind": group["kind"], "id": item["id"], "name": info["item"]["name"],
            "textKinds": list(dict.fromkeys(texts)), "files": files,
            "sources": [{"name": s["name"], "url": s["url"], "origin": s["origin"]} for s in sources]}


def scope_hash(selected, groups, drafts, omitted):
    return signature({"selection": selected, "groups": groups, "drafts": drafts, "omittedDraftCount": omitted})


@router.post("/api/export/preview")
def preview_export(body: ExportPreview):
    base = unique_refs(body.items)
    selected = unique_refs([*body.items, *body.additional])
    with db() as conn:
        groups, drafts, omitted, options = export_plan(conn, selected, len(base))
        known = {(g["kind"], g["item"]["id"]): g for g in groups}
        extra = {(r["kind"], r["id"]) for r in selected[len(base):]}
        base_keys = {(r["kind"], r["id"]) for r in base}
        candidates = []
        for kind, key in sorted((options | extra) - base_keys):
            if kind not in ("cards", "captures", "thoughts"):
                continue
            group = known.get((kind, key))
            if group is None:
                try:
                    group = export_groups(conn, [{"kind": kind, "id": key}])[0]
                except HTTPException as e:
                    if e.status_code in (404, 410):
                        continue
                    raise
                prepare_export_groups([group], member_keys([group]))
            candidates.append(describe_group(group))
        return {"selected": selected, "base": [describe_group(g) for g in groups[:len(base)]],
                "options": candidates, "includedDraftCount": len(drafts), "omittedDraftCount": omitted,
                "previewHash": scope_hash(selected, groups, drafts, omitted)}


@router.post("/api/export")
def export(body: Selection):
    with tempfile.NamedTemporaryFile(suffix=".zip", delete=False) as f:
        target = Path(f.name)
    try:
        with db() as conn:
            selected = unique_refs(body.items)
            groups, drafts, omitted_drafts, _ = export_plan(conn, selected)
            if body.previewHash and body.previewHash != scope_hash(selected, groups, drafts, omitted_drafts):
                raise HTTPException(409, "The record or draft changed. Refresh the preview first.")
            manifest = {
                "schemaVersion": VERSION,
                **identity(conn),
                "created": stamp(),
                "selection": selected,
                "groups": groups,
                "drafts": drafts,
                "omittedDraftCount": omitted_drafts,
            }
        lines = ["# Jianxiang export", ""]
        files = set()
        for group in groups:
            item = group["item"]
            title = (
                item.get("title")
                or item.get("caption")
                or item.get("filename")
                or item.get("text")
                or item.get("url")
                or "Item"
            )
            lines += [
                "## " + title.splitlines()[0],
                "",
                f"ID {item['id']} · Version {item['version']}",
            ]
            if item.get("clue"):
                lines += ["", "Personal clue", item["clue"]]
            if group["kind"] == "cards":
                lines += ["", f"Reading {item['reading']} · Purchase {item['purchase']}"]
            for s in group["sources"]:
                lines += [
                    "",
                    "### Originals and sources",
                    "",
                    s["source"] + " · " + s["captured_at"],
                ]
                if s["url"]:
                    lines += ["", "Original link", s["url"]]
                if s["original_text"]:
                    lines += ["", "Page content" if s["kind"] == "link" else "Shared text", s["original_text"]]
                elif s["kind"] == "link":
                    lines += ["", "Page content", s["content_message"] or "Page content unavailable"]
                if s["ocr_text"]:
                    lines += ["", "Recognized text", s["ocr_text"]]
                if s["annotation"]:
                    lines += ["", "Correction", s["annotation"]]
                if s["digest"]:
                    files.add(s["digest"])
                    lines += ["", "[Open original](files/" + s["digest"] + ")"]
                for m in group["materials"][s["id"]]:
                    if m.get("digest"):
                        digest = m["digest"]
                        files.add(digest)
                        label = "Additional video" if m["kind"] == "video" else "Additional photo"
                        lines += ["", label, "[Open original](files/" + digest + ")"]
                    if m.get("text"):
                        lines += ["", "Additional text", m["text"]]
            for t in group["thoughts"]:
                lines += ["", "### My words", "", t["captured_at"], "", t["text"]]
                if t["edited_text"]:
                    lines += ["", "My revision", t["edited_text"]]
        for d in drafts:
            lines += [
                "",
                "## " + d["kind"] + " draft",
                "",
                d["provider"] + " · " + d["status"],
                *(key + " · " + note for key, note in d["source_limits"].items()),
                "",
                d["body"],
            ]
        with ZipFile(target, "w", ZIP_DEFLATED) as out:
            out.writestr("Records.md", "\n".join(lines))
            out.writestr("manifest.json", pack(manifest))
            for digest in sorted(files):
                add_original(out, digest)
        return FileResponse(
            target,
            media_type="application/zip",
            filename="jianxiang-export.zip",
            headers={"X-JX-Omitted-Drafts": str(omitted_drafts)},
            background=BackgroundTask(target.unlink, missing_ok=True),
        )
    except Exception:
        target.unlink(missing_ok=True)
        raise


def backup(dest):
    original_directory()
    dest = unused_target(dest, "The backup file already exists.")
    print(LIBRARY_NOTICE, file=sys.stderr, flush=True)
    warn_permissions(dest.parent, "Backup destination")
    private_directory(dest.parent)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        database = Path(tmp) / "library.sqlite3"
        outpath = Path(tmp) / "backup.zip"
        database.touch(mode=0o600, exist_ok=False)
        outpath.touch(mode=0o600, exist_ok=False)
        with (
            sqlite3.connect(DATA / "library.sqlite3") as src,
            sqlite3.connect(database) as dst,
        ):
            src.backup(dst)
        with sqlite3.connect(database) as snap:
            meta = identity(snap)
            digests = [
                r[0] for r in snap.execute("SELECT digest FROM files ORDER BY digest")
            ]
            staged = [
                r[0]
                for r in snap.execute(
                    """SELECT DISTINCT digest FROM item_staging
                       WHERE digest IS NOT NULL AND digest NOT IN (SELECT digest FROM files)
                       ORDER BY digest"""
                )
            ]
            counts = {
                t: snap.execute("SELECT count(*) FROM " + t).fetchone()[0]
                for t in (
                    "captures",
                    "thoughts",
                    "cards",
                    "materials",
                    "operations",
                    "conflicts",
                    "drafts",
                    "topics",
                    "items",
                    "item_parts",
                    "item_versions",
                    "item_staging",
                )
            }
        with ZipFile(outpath, "w", ZIP_DEFLATED) as out:
            out.write(database, "library.sqlite3")
            for digest in digests + staged:
                add_original(out, digest)
            out.writestr(
                "manifest.json",
                pack(
                    {
                        **meta,
                        "schemaVersion": VERSION,
                        "created": stamp(),
                        "databaseSHA256": file_hash(database),
                        "files": digests,
                        "stagingFiles": staged,
                        "counts": counts,
                    }
                ),
            )
        os.link(outpath, dest)
    return {"backup": str(dest), "counts": counts, **meta}


def extract_verified(z, member, expected, stage):
    if not re.fullmatch("[a-f0-9]{64}", expected):
        raise ValueError("Invalid verification ID")
    path = stage / member
    path.touch(mode=0o600, exist_ok=False)
    with z.open(member) as src, path.open("wb") as dst:
        shutil.copyfileobj(src, dst)
    if file_hash(path) != expected:
        raise ValueError("Backup verification failed for " + member)


def staged_digests(conn):
    if not conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='item_staging'"
    ).fetchone():
        return set()
    return {
        r[0]
        for r in conn.execute(
            "SELECT DISTINCT digest FROM item_staging WHERE digest IS NOT NULL"
        )
    } - {r[0] for r in conn.execute("SELECT digest FROM files")}


def restore_preupgrade(z, stage, dest):
    """Restore a pre-upgrade snapshot (legacy.json) untouched: the database keeps
    its original schema so the frozen old program can open it and read it back."""
    m = json.loads(z.read("legacy.json"))
    declared = "stagingFiles" in m
    staged = m.get("stagingFiles", [])
    for digest in m["files"] + staged:
        extract_verified(z, "files/" + digest, digest, stage)
    path = stage / "library.sqlite3"
    if m.get("databaseSHA256"):
        extract_verified(z, "library.sqlite3", m["databaseSHA256"], stage)
    else:
        path.touch(mode=0o600, exist_ok=False)
        with z.open("library.sqlite3") as src, path.open("wb") as dst:
            shutil.copyfileobj(src, dst)
    with sqlite3.connect(path) as conn:
        conn.row_factory = sqlite3.Row
        if conn.execute("PRAGMA user_version").fetchone()[0] != m["schemaVersion"]:
            raise ValueError("The backup version does not match the database.")
        if conn.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
            raise ValueError("The backup contains invalid references.")
        have = {r[0] for r in conn.execute("SELECT digest FROM files")}
        if have != set(m["files"]):
            raise ValueError("The manifest does not match this library.")
        still_staged = staged_digests(conn)
        unconfirmed = set()
        if declared:
            # A snapshot that names its staged set must be complete.
            if set(staged) != still_staged:
                raise ValueError("The staged file manifest is incomplete.")
        else:
            unconfirmed = still_staged
        if conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='metadata'"
        ).fetchone():
            conn.execute(
                "UPDATE metadata SET value=? WHERE key='serverInstanceId'",
                (str(uuid4()),),
            )
        if conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='devices'"
        ).fetchone():
            conn.execute("UPDATE devices SET revoked=1")
        schema = conn.execute("PRAGMA user_version").fetchone()[0]
    publish_restored_directory(stage, dest)
    return {
        "target": str(dest),
        "schemaVersion": m["schemaVersion"],
        "snapshotSchema": schema,
        "unconfirmedStaging": sorted(unconfirmed),
    }


def restore(archive, dest):
    dest = unused_target(dest, "Restore to a new directory.")
    private_directory(dest.parent)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp) / "restore"
        private_directory(stage / "files")
        with ZipFile(archive) as z:
            if "manifest.json" not in z.namelist():
                if "legacy.json" not in z.namelist():
                    raise ValueError("Missing backup manifest.")
                return restore_preupgrade(z, stage, dest)
            m = json.loads(z.read("manifest.json"))
            if m["schemaVersion"] != VERSION:
                raise ValueError("Unsupported backup version.")
            staged = m.get("stagingFiles", [])
            for name, expected in [
                ("library.sqlite3", m["databaseSHA256"]),
                *(("files/" + d, d) for d in m["files"]),
                *(("files/" + d, d) for d in staged),
            ]:
                extract_verified(z, name, expected, stage)
        with sqlite3.connect(stage / "library.sqlite3") as conn:
            if (
                conn.execute("PRAGMA integrity_check").fetchone()[0] != "ok"
                or conn.execute("PRAGMA foreign_key_check").fetchone()
            ):
                raise ValueError("The backup contains invalid references.")
            if identity(conn)["libraryId"] != m["libraryId"] or {
                r[0] for r in conn.execute("SELECT digest FROM files")
            } != set(m["files"]):
                raise ValueError("The manifest does not match this library.")
            still_staged = staged_digests(conn)
            unconfirmed = set()
            if "stagingFiles" in m:
                # A manifest that declares its staged set must cover it exactly;
                # a partial list is a failed backup, not a successful restore.
                if set(staged) != still_staged:
                    raise ValueError("The staged file manifest is incomplete.")
            else:
                # Older packages list no stagingFiles; any staged rows keep their
                # unconfirmed state and are declared as the recoverable scope.
                unconfirmed = still_staged
            counted = (
                "captures",
                "thoughts",
                "cards",
                "materials",
                "operations",
                "conflicts",
                "drafts",
                "topics",
                "items",
                "item_parts",
                "item_versions",
                "item_staging",
            )
            for table in m["counts"]:
                if table not in counted:
                    raise ValueError("Invalid table name in backup.")
                if (
                    conn.execute("SELECT count(*) FROM " + table).fetchone()[0]
                    != m["counts"][table]
                ):
                    raise ValueError("Record counts differ.")
            conn.execute(
                "UPDATE metadata SET value=? WHERE key='serverInstanceId'",
                (str(uuid4()),),
            )
            conn.execute("UPDATE devices SET revoked=1")
        publish_restored_directory(stage, dest)
    return {"target": str(dest), "libraryId": m["libraryId"], "counts": m["counts"],
            "unconfirmedStaging": sorted(unconfirmed)}


if __name__ == "__main__":
    import argparse

    p = argparse.ArgumentParser()
    p.add_argument("action", choices=["backup", "restore", "migrate", "check"])
    p.add_argument("paths", nargs="*")
    a = p.parse_args()
    config.validate()
    if a.action == "backup":
        if not (DATA / "library.sqlite3").is_file():
            p.error("Source library not found.")
        print(
            pack(
                backup(
                    a.paths[0]
                    if a.paths
                    else config.BACKUPS / ("jianxiang-" + str(uuid4()) + ".zip")
                )
            )
        )
    elif a.action == "restore":
        if len(a.paths) != 2:
            p.error("Provide the backup and a new directory.")
        print(pack(restore(*a.paths)))
    elif a.action == "migrate":
        initialize()
        with db() as c:
            print(pack(dict(schemaVersion=VERSION, **identity(c))))
    else:
        original_directory()
        print(
            pack(
                {
                    "profile": config.PROFILE,
                    "modelProvider": config.MODEL_MODE,
                    "storage": "filesystem",
                    "schemaVersion": VERSION,
                }
            )
        )
