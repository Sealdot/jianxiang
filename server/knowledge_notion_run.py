"""Run one non-destructive archive. Once page creation is in doubt all further actions are read-only."""

import hashlib
import json
import math
import os
from uuid import UUID
from fastapi import HTTPException

from . import knowledge_notion as api
from . import knowledge_notion_proof as proof
from .content import pack, stamp
from .store import db, read_original, required, stream_digest


class ScopeChanged(Exception):
    pass


def execute(op):
    from . import knowledge as service

    bundle = json.loads(op["payload"])["bundle"]
    progress = json.loads(op["receipt"] or "{}")
    files = progress.setdefault("files", {})
    reconcile = bool(op["remote_ref"]) or op["phase"] in {
        "creating", "created", "verifying", "located", "appending", "reconciling", "verified",
    }

    def persist(**values):
        service._persist(op["id"], op["authority_version"], **values)
        if op["origin"] != "manual" and values.get("status") in ("uncertain", "failed"):
            from .auto_archive import hold_failed_rule
            with db(write=True) as conn:
                hold_failed_rule(conn, op["id"], op["authority_version"])

    def context():
        with db() as conn:
            ids = service._ids(conn)
            live = required(conn, "knowledge_operations", op["id"])
            if live["authority_version"] != op["authority_version"] or live["status"] != "running":
                raise ScopeChanged("Permissions changed. Check the current receipt.")
            try:
                target = service.authority.check(conn, live)
            except HTTPException as error:
                raise ScopeChanged(error.detail) from error
            cfg = json.loads(target["config"])
            return cfg, service._credential(conn, cfg["credential"], ids, live["registrar_device"])

    def transport(method, path, headers, body):
        # Covers retries within the HTTP client and every request in paginated readback.
        context()
        return (service.TRANSPORT or api.http_transport)(method, path, headers, body)

    def download(url):
        context()
        for chunk in (service.DOWNLOAD or api.NotionClient._fetch)(url):
            context()
            yield chunk

    def finish(page_id):
        uploads = {a["part_id"]: (files.get(a["part_id"], {}).get("upload") or "unknown")
                   for a in bundle["attachments"]}
        problems, snapshot, url, actual = proof.inspect_page(client, page_id, bundle, cfg, uploads)
        receipt = {**progress, "page": page_id, "url": url, "marker": bundle["marker"],
                   "verified_at": stamp(), "verified": not problems, "originals": actual}
        persist(status="uncertain" if problems else "succeeded", remote_ref=page_id, remote_rev=snapshot,
                phase="reconciling" if problems else "verified", receipt=pack(receipt), detail="；".join(problems))

    def reconcile_page(known):
        if known:
            finish(known)
            return
        matches = proof.find_marker(client, cfg, bundle)
        if len(matches) == 1:
            persist(remote_ref=matches[0], phase="reconciling")
            finish(matches[0])
        else:
            detail = "No matching page found yet." if not matches else "Several matching pages found"
            persist(status="uncertain", phase="reconciling", receipt=pack(progress),
                    detail=detail + ". Check the destination or select an existing page to verify.")

    try:
        cfg, cred = context()
        token = service.notion_token(cred)
        if not token:
            raise ScopeChanged("Reconnect this Notion destination.")
        client = api.NotionClient(token, transport=transport, download=download)
        me = client.verify()
        if me.get("type") != "bot" or not proof.same_id(me.get("id"), cfg.get("bot_id")):
            raise ScopeChanged("Notion integration identity changed. Renew access.")
        data_source = client.data_source(cfg["data_source"])
        if not proof.same_id(data_source.get("id"), cfg["data_source"]) or data_source.get("in_trash"):
            raise ScopeChanged("Cannot verify the approved data source.")
        properties = data_source.get("properties") or {}
        for name, prop_id, kind in [(cfg["title_property"]["name"], cfg["title_property"]["id"], "title"),
                                    (cfg.get("marker_property"), cfg.get("marker_id"), "rich_text")]:
            if name and ((properties.get(name) or {}).get("id") != prop_id or (properties.get(name) or {}).get("type") != kind):
                raise ScopeChanged("Review the mapping after a Notion property or type change.")
        if reconcile:
            reconcile_page(op["remote_ref"])
            return

        # Check all local originals and the entire page before transmitting selected bytes.
        proof.page_body(bundle, cfg, {a["part_id"]: "00000000-0000-0000-0000-000000000000" for a in bundle["attachments"]})
        workspace_limit = ((me.get("bot") or {}).get("workspace_limits") or {}).get("max_file_upload_size_in_bytes")
        for a in bundle["attachments"]:
            with read_original(a["digest"]) as src:
                size = os.fstat(src.fileno()).st_size
                if a.get("size") is not None and size != a["size"]:
                    raise ScopeChanged("Original size differs from the approved selection.")
                if (workspace_limit and size > workspace_limit) or size > api.READBACK_LIMIT:
                    raise ScopeChanged("The original exceeds the current upload limit.")
                if stream_digest(src) != a["digest"]:
                    raise ScopeChanged("Local digest differs from the approved selection.")
                a["size"] = size

        uploads = {}
        for a in bundle["attachments"]:
            context()
            pid, size = a["part_id"], a["size"]
            name, mime = a.get("filename") or "Original", a.get("mime") or "application/octet-stream"
            slot = files.setdefault(pid, {"sha256": a["digest"], "size": size})
            upload_id = slot.get("upload")
            if upload_id:
                try:
                    upload = client.retrieve_file_upload(upload_id)
                except api.NotionError as error:
                    if error.status != 404:
                        raise
                    upload = {"status": "expired"}
                if upload.get("status") == "uploaded":
                    slot["state"] = "uploaded"
                    uploads[pid] = upload_id
                    continue
            # Only unattached temporary uploads may be replaced. Reconciliation never reaches this path.
            count = math.ceil(size / api.PART_SIZE) if size > api.SINGLE_UPLOAD_LIMIT else 1
            upload = client.file_upload_create(name, mime, count)
            upload_id = str(UUID(upload["id"]))
            slot.update(upload=upload_id, state="staging")
            persist(receipt=pack(progress), phase="uploading")
            sha = hashlib.sha256()
            with read_original(a["digest"]) as src:
                for number in range(1, count + 1):
                    context()
                    chunk = src.read(api.PART_SIZE if count > 1 else api.SINGLE_UPLOAD_LIMIT + 1)
                    sha.update(chunk)
                    upload = client.file_upload_send(upload_id, chunk, name, mime, number if count > 1 else None)
            if sha.hexdigest() != a["digest"]:
                raise ScopeChanged("The original changed during upload. Page creation stopped.")
            if count > 1:
                context()
                upload = client.complete_upload(upload_id)
            if upload.get("status") != "uploaded":
                upload = client.retrieve_file_upload(upload_id)
            if upload.get("status") != "uploaded" or not proof.same_id(upload.get("id"), upload_id):
                raise ScopeChanged("Notion has not confirmed the complete upload.")
            slot["state"] = "uploaded"
            uploads[pid] = upload_id
            persist(receipt=pack(progress), phase="uploading")

        body = proof.page_body(bundle, cfg, uploads)
        context()
        persist(phase="creating", receipt=pack(progress))
        reconcile = True
        try:
            page_id = client.create_page(body).get("id")
        except api.NotionError as error:
            page_id = error.committed.get("resource_id")
            if not page_id:
                if 400 <= error.status < 500 and error.status not in (408, 409):
                    # Explicitly rejected by the provider: nothing was committed.
                    persist(status="failed", phase="prepared", receipt=pack(progress),
                            detail="Page creation rejected (" + error.code + ")")
                    return
                reconcile_page(None)
                return
        if not page_id:
            reconcile_page(None)
            return
        page_id = str(UUID(page_id))
        persist(remote_ref=page_id, phase="verifying", receipt=pack(progress))
        finish(page_id)
    except (ScopeChanged, OSError, ValueError) as error:
        detail = str(error) if isinstance(error, ScopeChanged) else "Unable to verify the selected file or receipt."
        persist(status="uncertain" if reconcile else "failed", detail=detail)
    except api.NotionError as error:
        persist(status="uncertain" if reconcile else "failed",
                detail="Destination verification pending (" + error.code + ")" if reconcile else "Archive incomplete (" + error.code + ")：" + str(error))
