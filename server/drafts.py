import json
import os
import threading
import time
from typing import Literal
from urllib.parse import urlsplit
from uuid import UUID, uuid4

from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, Field
from . import auth, config
from .content import MaterialScope, DraftRef, draft_snapshot, draft_source_list, pack, parameters, signature, snapshot, source_limits, stamp
from .organize import Settings
from .schema import identity
from .provider import ProviderError, generate, mock_server
from .store import db, required, rows

router = APIRouter()


class DraftSelection(BaseModel):
    selection: list[DraftRef] = Field(min_length=1, max_length=40)
    material_scope: MaterialScope = Field(default_factory=MaterialScope)


class LibraryRef(BaseModel, extra="forbid"):
    libraryId: UUID
    serverInstanceId: UUID


class Job(DraftSelection):
    id: UUID
    kind: Literal["Summary", "Suggested tags", "Knowledge card", "Method card", "AI product card"]
    topic: UUID | None = None
    overrides: Settings = Field(default_factory=Settings)
    preview_hash: str | None = Field(default=None, pattern="^[a-f0-9]{64}$")
    library: LibraryRef | None = None


def present(conn, d):
    selection = json.loads(d["selection"])
    params = json.loads(d["params"])
    scope = params.get("materialScope")
    current = None
    try:
        groups = snapshot(conn, selection) if scope is None else draft_snapshot(conn, selection, MaterialScope(**scope))
        current = signature(groups)
    except HTTPException:
        pass
    frozen = json.loads(d["snapshot"])
    return dict(
        d,
        selection=selection,
        params=params,
        library=identity(conn),
        snapshot=frozen,
        inputs=draft_source_list(frozen),
        source_limits=source_limits(frozen, scope),
        stale=current != d["input_hash"],
    )


def model_destination():
    # The hash distinguishes differently configured endpoint paths on the same host.
    return signature([config.MODEL_MODE, config.MODEL, config.ENDPOINT])


def preview_seal(conn, groups, scope):
    if any(group["kind"] == "items" for group in groups):
        return signature(["item-draft-v1", identity(conn), model_destination(), scope.model_dump(), groups])
    return signature(groups)


@router.post("/api/draft-inputs/preview")
def input_preview(body: DraftSelection):
    with db() as conn:
        groups = draft_snapshot(conn, [ref.model_dump(mode="json") for ref in body.selection], body.material_scope)
        return {"inputs": draft_source_list(groups), "limits": source_limits(groups, body.material_scope),
                "destination": {"mode": config.MODEL_MODE, "model": config.MODEL or None,
                                "host": urlsplit(config.ENDPOINT).hostname if config.MODEL_MODE == "http" else None},
                "library": identity(conn), "snapshot": groups,
                "material_scope": body.material_scope, "input_hash": preview_seal(conn, groups, body.material_scope)}


@router.post("/api/drafts")
def create(body: Job, http_request: Request):
    if config.MODEL_MODE == "off":
        raise HTTPException(503, "The model is off. You can still organize manually.")
    has_items = any(ref.kind == "items" for ref in body.selection)
    initiator = auth.device(http_request) if has_items else None
    if has_items and initiator is None:
        raise HTTPException(401, "Connect to the current library first.")
    if has_items and (not body.preview_hash or body.library is None):
        raise HTTPException(422, "Preview the selected material before creating a draft.")
    selection = []
    for ref in body.selection:
        entry = ref.model_dump(mode="json")
        if entry["parts"] is None:
            # Keep the stored selection shape of drafts created before
            # per-part picking existed so their retries still match.
            del entry["parts"]
        selection.append(entry)
    request = body.model_dump(mode="json", exclude={"preview_hash"})
    if request["library"] is None:
        del request["library"]
    for ref in request["selection"]:
        if ref["parts"] is None:
            del ref["parts"]
    request_hash = signature(request)
    with db(write=True) as conn:
        if body.library is not None:
            ids = identity(conn)
            if (
                ids.get("libraryId") != str(body.library.libraryId)
                or ids.get("serverInstanceId") != str(body.library.serverInstanceId)
            ):
                raise HTTPException(409, "The library or server instance has changed. Refresh the preview.")
        old = conn.execute(
            "SELECT * FROM drafts WHERE id=?", (str(body.id),)
        ).fetchone()
        if old:
            expected_hash = request_hash
            if "material_scope" not in body.model_fields_set and "materialScope" not in json.loads(old["params"]):
                expected_hash = signature({k: v for k, v in request.items() if k != "material_scope"})
            if (
                old["selection"] != pack(selection)
                or old["kind"] != body.kind
                or (old["request_hash"] and old["request_hash"] != expected_hash)
            ):
                raise HTTPException(409, "Job ID already used.")
            return present(conn, dict(old))
        source = draft_snapshot(conn, selection, body.material_scope)
        input_hash = signature(source)
        if body.preview_hash and body.preview_hash != preview_seal(conn, source, body.material_scope):
            raise HTTPException(409, "The record changed. Refresh your selection.")
        params, version = parameters(conn, body.topic, body.overrides.values())
        params.update(
            topicVersion=version, topic=str(body.topic) if body.topic else None,
            materialScope=body.material_scope.model_dump(),
        )
        if has_items:
            params["itemDispatch"] = {"library": identity(conn), "destination": model_destination(),
                                      "device": initiator["id"]}
        if body.topic:
            params["topicName"] = required(conn, "topics", body.topic)["name"]
        conn.execute(
            """INSERT INTO drafts(id,kind,selection,snapshot,input_hash,params,provider,model,status,created,request_hash)
                     VALUES(?,?,?,?,?,?,?,?,'queued',?,?)""",
            (
                str(body.id),
                body.kind,
                pack(selection),
                pack(source),
                input_hash,
                pack(params),
                config.MODEL_MODE,
                config.MODEL,
                stamp(),
                request_hash,
            ),
        )
        result = present(conn, required(conn, "drafts", body.id))
    worker.wake.set()
    return result


@router.get("/api/drafts")
def list_drafts():
    with db() as conn:
        return [
            present(conn, d)
            for d in rows(conn, "SELECT * FROM drafts ORDER BY created DESC LIMIT 150")
        ]


@router.get("/api/drafts/{key}")
def get(key: UUID):
    with db() as conn:
        return dict(
            present(conn, required(conn, "drafts", key)),
            history=rows(
                conn,
                "SELECT * FROM draft_versions WHERE draft=? ORDER BY id",
                (str(key),),
            ),
        )


@router.get("/api/items/{table}/{key}/drafts")
def item_drafts(table: str, key: UUID):
    with db() as conn:
        records = rows(
            conn,
            """SELECT DISTINCT d.id,d.kind,d.status,d.body,d.provider,d.revision,d.selection,d.snapshot,d.params,d.created FROM drafts d
             LEFT JOIN adopted a ON a.draft=d.id WHERE (a.card_id=? AND ?='cards') OR EXISTS
             (SELECT 1 FROM json_each(d.selection) WHERE json_extract(value,'$.id')=? AND json_extract(value,'$.kind')=?)
             ORDER BY d.created DESC""",
            (str(key), table, str(key), table),
        )
        for record in records:
            record["inputs"] = draft_source_list(json.loads(record.pop("snapshot")))
            record["params"] = json.loads(record["params"])
        return records


class Action(BaseModel):
    action: Literal["edit", "adopt", "ignore", "cancel"]
    revision: int = Field(ge=1)
    text: str | None = Field(default=None, min_length=1, max_length=200000)


@router.patch("/api/drafts/{key}")
def act(key: UUID, body: Action):
    with db(write=True) as conn:
        d = present(conn, required(conn, "drafts", key))
        target = {
            "adopt": "adopted",
            "ignore": "ignored",
            "cancel": "cancelled",
            "edit": "review",
        }[body.action]
        if body.action != "edit" and d["status"] == target:
            return d
        if d["revision"] != body.revision:
            raise HTTPException(409, "The draft changed. Reload it.")
        if body.action == "cancel":
            if d["status"] not in ("queued", "running"):
                raise HTTPException(409, "Job finished.")
        elif d["status"] != "review" or (body.action == "adopt" and d["stale"]):
            raise HTTPException(409, "Review the status and regenerate the outdated draft.")
        value = body.text if body.action == "edit" else d["body"]
        if value is None:
            raise HTTPException(422, "Enter the draft text.")
        if body.action == "adopt":
            card_id = None
            kind = {"Knowledge card": "other", "Method card": "method", "AI product card": "ai"}.get(
                d["kind"]
            )
            if kind:
                card_id = str(uuid4())
                title = value.splitlines()[0].strip()[:160] or d["kind"]
                # An adopted result is independent of existing source cards.
                import unicodedata

                title_key = unicodedata.normalize("NFKC", title).casefold()
                if conn.execute(
                    "SELECT 1 FROM cards WHERE kind=? AND title_key=?",
                    (kind, title_key),
                ).fetchone():
                    title += " · " + card_id[:8]
                    title_key = unicodedata.normalize("NFKC", title).casefold()
                conn.execute(
                    "INSERT INTO cards(id,kind,title,title_key,created_at,summary_status,summary) VALUES(?,?,?,?,?,'adopted',?)",
                    (card_id, kind, title, title_key, stamp(), value),
                )
            if d["kind"] == "Suggested tags":
                try:
                    labels = json.loads(value)
                except ValueError:
                    labels = [
                        t.strip()
                        for t in value.replace("，", ",").split(",")
                        if t.strip()
                    ]
                if (
                    not isinstance(labels, list)
                    or not labels
                    or not all(
                        isinstance(t, str) and 0 < len(t.strip()) <= 80 for t in labels
                    )
                ):
                    raise HTTPException(
                        422, "Use an array of tags or short words separated by commas."
                    )
                for ref in d["selection"]:
                    item = required(conn, ref["kind"], ref["id"])
                    tags = list(dict.fromkeys([*json.loads(item["tags"]), *labels]))
                    if len(tags) > 60:
                        raise HTTPException(422, "This would exceed the limit of 60 tags.")
                    conn.execute(
                        "UPDATE " + ref["kind"] + " SET tags=? WHERE id=?",
                        (pack(tags), ref["id"]),
                    )
            conn.execute(
                "INSERT INTO adopted VALUES(?,?,?,?,?,?,?)",
                (
                    str(uuid4()),
                    str(key),
                    d["kind"],
                    value,
                    d["input_hash"],
                    stamp(),
                    card_id,
                ),
            )
        conn.execute(
            "UPDATE drafts SET status=?,body=?,revision=revision+1 WHERE id=?",
            (target, value, str(key)),
        )
        conn.execute(
            "INSERT INTO draft_versions VALUES(?,?,?,?,?)",
            (str(key), d["revision"] + 1, value, target, stamp()),
        )
        result = present(conn, required(conn, "drafts", key))
    if body.action == "cancel":
        worker.wake.set()
    return result


class DraftWorker:
    def start(self):
        self.stop = threading.Event()
        self.wake = threading.Event()
        self.mock = None
        self.endpoint = config.ENDPOINT
        if config.MODEL_MODE == "mock":
            self.mock, self.endpoint = mock_server()
        with db(write=True) as conn:
            conn.execute("UPDATE drafts SET status='queued' WHERE status='running'")
        self.thread = threading.Thread(
            target=self.run, daemon=True, name="draft-worker"
        )
        self.thread.start()

    def close(self):
        self.stop.set()
        self.wake.set()
        self.thread.join(timeout=config.TIMEOUT + 1)
        if self.mock:
            self.mock.shutdown()
            self.mock.server_close()

    def run(self):
        while not self.stop.is_set():
            self.wake.clear()
            if self.stop.is_set():
                return
            with db(write=True) as conn:
                row = conn.execute(
                    "SELECT * FROM drafts WHERE status='queued' AND retry_at<=? ORDER BY created LIMIT 1",
                    (time.time(),),
                ).fetchone()
                if row:
                    conn.execute(
                        "UPDATE drafts SET status='running',attempts=attempts+1 WHERE id=?",
                        (row["id"],),
                    )
                else:
                    next_retry = conn.execute(
                        "SELECT MIN(retry_at) FROM drafts WHERE status='queued'"
                    ).fetchone()[0]
            if not row:
                delay = None if next_retry is None else min(threading.TIMEOUT_MAX, max(0, next_retry - time.time()))
                self.wake.wait(delay)
                continue
            d = dict(row)
            status, reason, text, delay, model = "review", "", "", 0, d["model"]
            try:
                if d["provider"] != config.MODEL_MODE or config.MODEL_MODE == "off":
                    raise ProviderError("provider_changed")
                send_params = json.loads(d["params"])
                guard = send_params.pop("itemDispatch", None)
                if any(ref["kind"] == "items" for ref in json.loads(d["selection"])):
                    with db() as conn:
                        valid = (guard and guard.get("library") == identity(conn)
                                 and guard.get("destination") == model_destination()
                                 and conn.execute("SELECT 1 FROM devices WHERE id=? AND revoked=0 AND expires>?",
                                                  (guard.get("device"), time.time())).fetchone())
                    if not valid:
                        raise ProviderError("Confirm the current device and model destination again.")
                    # The item flow previews named materials. Global preferences can
                    # contain personal prose and are not part of that consent.
                    send_params = {"materialScope": send_params["materialScope"]}
                text, model = generate(
                    self.endpoint,
                    d["model"],
                    os.getenv("JX_MODEL_KEY", "local-sample"),
                    json.loads(d["snapshot"]),
                    d["kind"],
                    send_params,
                    d["id"],
                )
            except ProviderError as exc:
                reason = exc.code
                status = "queued" if exc.retry and d["attempts"] < 4 else "failed"
                delay = max(min(60, 2 ** (d["attempts"] + 1)), exc.delay)
            with db(write=True) as conn:
                applied = conn.execute(
                    """UPDATE drafts SET status=?,reason=?,body=?,model=?,retry_at=?,revision=revision+1
                    WHERE id=? AND status='running'""",
                    (status, reason, text, model, time.time() + delay, d["id"]),
                ).rowcount
                if applied and status == "review":
                    conn.execute(
                        "INSERT INTO draft_versions SELECT id,revision,body,status,? FROM drafts WHERE id=?",
                        (stamp(), d["id"]),
                    )


worker = DraftWorker()
