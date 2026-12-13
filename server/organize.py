import json
import sqlite3
import unicodedata
from datetime import date
from typing import Any, Literal
from uuid import UUID

from fastapi.responses import PlainTextResponse
from fastapi import APIRouter, HTTPException, Query, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from . import config
from .content import Ref, Table, pack, parameters, signature, stamp, visible
from .schema import FIELDS, identity
from .store import db, required, rows

router = APIRouter()


class Mutation(BaseModel):
    operationId: UUID
    baseVersion: int = Field(ge=1)
    changes: dict[str, Any]
    resolves: UUID | None = None


def normalized(conn, kind, changes):
    if not changes or not set(changes) <= set(FIELDS[kind]):
        raise HTTPException(422, "This field is read-only.")
    values = {}
    for field, value in changes.items():
        if field == "deleted":
            if type(value) not in (bool, int) or value not in (0, 1):
                raise HTTPException(422, "Invalid deletion state.")
            value = int(value)
        elif field == "tags":
            if (
                not isinstance(value, list)
                or len(value) > 60
                or not all(
                    isinstance(t, str) and 0 < len(t.strip()) <= 80 for t in value
                )
            ):
                raise HTTPException(422, "Invalid tags.")
            value = pack(list(dict.fromkeys(t.strip() for t in value)))
        elif field in ("capture_id", "card_id"):
            if value is not None:
                visible(conn, "cards" if field == "card_id" else "captures", value)
        elif not isinstance(value, str) or len(value) > 100000:
            raise HTTPException(422, "Text too long or invalid.")
        elif (field == "title" and not 1 <= len(value.strip()) <= 240) or (
            field == "edited_text" and not value.strip()
        ):
            raise HTTPException(422, "Provide a title or edited text.")
        elif (
            field == "reading"
            and value not in ("want", "reading", "finished")
            or field == "purchase"
            and value not in ("unset", "want", "bought")
        ):
            raise HTTPException(422, "Invalid book status.")
        values[field] = value
    return values


@router.post("/api/items/{kind}/{key}/operations")
def mutate(kind: Table, key: UUID, body: Mutation):
    return apply_mutation(kind, str(key), body)


def apply_mutation(kind, key, body):
    op = str(body.operationId)
    fingerprint = signature([kind, key, body.model_dump(mode="json")])
    with db(write=True) as conn:
        old = conn.execute("SELECT * FROM operations WHERE id=?", (op,)).fetchone()
        if old:
            if old["request_hash"] != fingerprint:
                raise HTTPException(409, "This operation ID was used for another change.")
            reply = json.loads(old["result"])
            reply.update(identity(conn))
            return JSONResponse(reply, status_code=409 if "conflict" in reply else 200)
        current = required(conn, kind, key)
        fields = normalized(conn, kind, body.changes)
        if (
            kind == "cards"
            and current["kind"] != "book"
            and {"reading", "purchase"} & fields.keys()
        ):
            raise HTTPException(422, "Reading and purchase status apply only to books.")
        revision = current["version"]
        remote = {k: current[k] for k in FIELDS[kind]}
        if body.baseVersion == revision:
            base = remote
        else:
            saved = conn.execute(
                "SELECT data FROM versions WHERE kind=? AND id=? AND version=?",
                (kind, key, body.baseVersion),
            ).fetchone()
            base = json.loads(saved["data"]) if saved else None
        conflict = (
            base is None
            or (
                current["deleted"]
                and fields.get("deleted") != 0
                and any(v != remote[k] for k, v in fields.items())
            )
            or any(base[k] != remote[k] and v != remote[k] for k, v in fields.items())
        )
        if body.resolves:
            prior = required(conn, "conflicts", body.resolves)
            if prior["kind"] != kind or prior["entity"] != key or prior["resolved"]:
                raise HTTPException(409, "Conflict record changed.")
            if conflict:
                raise HTTPException(409, "The record changed again. Reload and compare both versions.")
        if conflict:
            conn.execute(
                "INSERT INTO conflicts VALUES(?,?,?,?,?,?,?,?,?,NULL)",
                (
                    op,
                    kind,
                    key,
                    body.baseVersion,
                    revision,
                    pack(base),
                    pack(fields),
                    pack(remote),
                    stamp(),
                ),
            )
            reply = {
                "detail": "Compare both versions of the changed field.",
                "conflict": op,
                "version": revision,
            }
        else:
            if "title" in fields:
                fields["title"] = fields["title"].strip()
                fields["title_key"] = unicodedata.normalize(
                    "NFKC", fields["title"]
                ).casefold()
            try:
                conn.execute(
                    f"UPDATE {kind} SET "
                    + ",".join(k + "=?" for k in fields)
                    + " WHERE id=?",
                    (*fields.values(), key),
                )
            except sqlite3.IntegrityError as exc:
                raise HTTPException(409, "Duplicate title or invalid link.") from exc
            if body.resolves:
                conn.execute(
                    "UPDATE conflicts SET resolved=? WHERE id=?",
                    (op, str(body.resolves)),
                )
            reply = {
                "id": key,
                "version": required(conn, kind, key)["version"],
                "operationId": op,
            }
        reply.update(identity(conn))
        conn.execute(
            "INSERT INTO operations VALUES(?,?,?,?,?,?)",
            (op, kind, key, fingerprint, pack(reply), stamp()),
        )
    return JSONResponse(reply, status_code=409 if conflict else 200)


@router.get("/api/operations/{op}")
def receipt(op: UUID):
    with db() as conn:
        row = required(conn, "operations", op)
        problem = conn.execute(
            "SELECT resolved FROM conflicts WHERE id=?", (str(op),)
        ).fetchone()
        ids = identity(conn)
        result = json.loads(row["result"])
        reply = {
            "id": str(op),
            "kind": row["kind"],
            "entity": row["entity"],
            "libraryId": ids.get("libraryId"),
            "serverInstanceId": ids.get("serverInstanceId"),
            "resolved": problem["resolved"] if problem else None,
            "result": result,
        }
        for field in ("version", "manifest_hash"):
            if result.get(field) is not None:
                reply[field] = result[field]
        return reply


@router.get("/api/conflicts")
def conflicts():
    with db() as conn:
        result = []
        for event in rows(
            conn, "SELECT * FROM conflicts WHERE resolved IS NULL ORDER BY created"
        ):
            item = required(conn, event["kind"], event["entity"])
            local = json.loads(event["local"])
            result.append(
                dict(
                    event,
                    local=local,
                    remote=json.loads(event["remote"]),
                    base=json.loads(event["base"]),
                    current={k: item[k] for k in local},
                    current_version=item["version"],
                    deleted=bool(item["deleted"]),
                )
            )
        return result


@router.get("/api/trash")
def trash():
    with db() as conn:
        return [
            {
                "kind": k,
                "id": r["id"],
                "version": r["version"],
                "label": r.get("title")
                or r.get("caption")
                or r.get("text")
                or r.get("filename")
                or r.get("url")
                or "Capture",
            }
            for k in FIELDS
            for r in rows(conn, f"SELECT * FROM {k} WHERE deleted=1")
        ]


@router.get("/api/items/{kind}/{key}")
def item(kind: Table, key: UUID, as_text: bool = False):
    with db() as conn:
        row = visible(conn, kind, key)
        if as_text and kind == "thoughts":
            return PlainTextResponse(row["text"])
        if as_text and kind == "captures":
            original = row["url"] or row["original_text"]
            if original is not None:
                return PlainTextResponse(original)
        return row


class Settings(BaseModel):
    language: str | None = Field(default=None, max_length=60)
    length: str | None = Field(default=None, max_length=60)
    angle: str | None = Field(default=None, max_length=500)

    def values(self):
        return self.model_dump(exclude_none=True)


@router.get("/api/preferences")
def preferences():
    with db() as conn:
        return {"effective": parameters(conn)[0], "book_search_url": config.PURCHASE}


@router.put("/api/preferences")
def set_preferences(body: Settings):
    with db(write=True) as conn:
        conn.execute(
            "INSERT OR REPLACE INTO metadata VALUES('preferences',?)",
            (pack(body.values()),),
        )
    return preferences()


class View(BaseModel):
    q: str = Field(default="", max_length=250)
    type: str = Field(default="", max_length=40)
    source: str = Field(default="", max_length=100)
    since: date | None = None
    until: date | None = None


class Topic(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    query: View = Field(default_factory=View)
    preset: Settings = Field(default_factory=Settings)
    version: int = Field(default=0, ge=0)


@router.get("/api/topics")
def topics():
    with db() as conn:
        return [
            dict(
                t,
                query=json.loads(t["query"]),
                preset=json.loads(t["preset"]),
                members=rows(
                    conn,
                    "SELECT kind,entity AS id FROM members WHERE topic=? ORDER BY kind,entity",
                    (t["id"],),
                ),
            )
            for t in rows(conn, "SELECT * FROM topics ORDER BY name")
        ]


@router.put("/api/topics/{key}")
def save_topic(key: UUID, body: Topic):
    query = pack(body.query.model_dump(mode="json", exclude_none=True))
    preset = pack(body.preset.values())
    with db(write=True) as conn:
        old = conn.execute("SELECT * FROM topics WHERE id=?", (str(key),)).fetchone()
        if old and (old["name"], old["query"], old["preset"]) == (
            body.name,
            query,
            preset,
        ):
            return dict(old)
        if (old["version"] if old else 0) != body.version:
            raise HTTPException(409, "Topic changed. Reload.")
        conn.execute(
            """INSERT INTO topics VALUES(?,?,?,?,1) ON CONFLICT(id) DO UPDATE SET name=excluded.name,
                     query=excluded.query,preset=excluded.preset,version=topics.version+1""",
            (str(key), body.name, query, preset),
        )
        return required(conn, "topics", key)


@router.delete("/api/topics/{key}")
def remove_topic(key: UUID, version: int):
    with db(write=True) as conn:
        if not conn.execute(
            "DELETE FROM topics WHERE id=? AND version=?", (str(key), version)
        ).rowcount:
            raise HTTPException(409, "Topic version changed.")
    return {"removed": True}


@router.put("/api/topics/{key}/members/{kind}/{entity}")
@router.delete("/api/topics/{key}/members/{kind}/{entity}")
def membership(key: UUID, kind: Literal["items","captures","thoughts","cards"], entity: UUID, request: Request):
    with db(write=True) as conn:
        required(conn, "topics", key)
        visible(conn, kind, entity)
        args = (str(key), kind, str(entity))
        if request.method == "PUT":
            conn.execute("INSERT OR IGNORE INTO members VALUES(?,?,?)", args)
        else:
            conn.execute(
                "DELETE FROM members WHERE topic=? AND kind=? AND entity=?", args
            )
    return {"id": entity}
