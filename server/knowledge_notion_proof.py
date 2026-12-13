"""Build a frozen Notion page and verify its public read-back representation."""

from __future__ import annotations

import hashlib
import json
from urllib.parse import urlsplit
from uuid import UUID

from . import knowledge_notion as api


def same_id(left, right):
    try:
        return UUID(str(left)) == UUID(str(right))
    except (ValueError, TypeError):
        return False


def plain(rich_text):
    # API writes use text.content. Reads return plain_text (and may also contain text.content).
    return "".join(part.get("plain_text", (part.get("text") or {}).get("content", "")) for part in rich_text or [])


def blocks(bundle):
    ref = bundle["ref"]
    result = [api.heading(2, "Jianxiang Archive")]
    for label, value in [
        ("Archive ID", bundle["marker"]),
        ("Source record", f"{ref['kind']}:{ref['id']} · v{ref['version']}"),
        ("Captured at", bundle["captured_at"]), ("Source", bundle["source"]),
    ]:
        result.extend(api.paragraphs(label + " " + str(value)))
    if bundle["tags"]:
        result.extend(api.paragraphs("Tags " + "、".join(bundle["tags"])))
    if bundle["clue"]:
        result.append(api.heading(3, "Personal clue"))
        result.extend(api.paragraphs(bundle["clue"]))
    for piece in bundle["words"]:
        result.append(api.heading(3, piece["label"]))
        result.extend(api.paragraphs(piece["text"]))
    for url in bundle["links"]:
        result.append({"object": "block", "type": "bookmark", "bookmark": {"url": url}})
    return result


def file_block(attachment, upload_id):
    name = attachment.get("filename") or "Original"
    # Captions survive the file_upload → file conversion and distinguish equal bytes and equal names.
    caption = name + "\nJianxiang part " + attachment["part_id"]
    return {"object": "block", "type": "file", "file": {
        "type": "file_upload", "file_upload": {"id": upload_id},
        "name": api.safe_filename(name), "caption": api.rich_text(caption),
    }}


def page_body(bundle, cfg, uploads):
    title = cfg["title_property"]
    props = {title["name"]: {"title": api.rich_text(bundle["title"])}}
    if cfg.get("marker_property"):
        props[cfg["marker_property"]] = {"rich_text": api.rich_text(bundle["marker"])}
    children = blocks(bundle)
    for item in bundle["attachments"]:
        children.append(file_block(item, uploads[item["part_id"]]))
    body = {"parent": {"type": "data_source_id", "data_source_id": cfg["data_source"]},
            "properties": props, "children": children}
    size = len(json.dumps(body, ensure_ascii=False).encode())
    if len(children) > api.CHILDREN_LIMIT or size > 500_000:
        raise api.NotionError("prepare", 422, "Select less material to fit a single Notion page write, then refresh.")
    return body


def canonical(block):
    kind = block.get("type", "")
    obj = block.get(kind) or {}
    if kind == "file":
        return kind, obj.get("name"), plain(obj.get("caption"))
    if kind == "bookmark":
        return kind, obj.get("url")
    if kind in ("paragraph", "heading_1", "heading_2", "heading_3", "heading_4"):
        return kind, plain(obj.get("rich_text"))
    return (kind,)


def inspect_page(client, page_id, bundle, cfg, uploads):
    """Return only durable, non-secret facts. Read every original from its actual page block."""
    expected = page_body(bundle, cfg, uploads)
    page = client.retrieve_page(page_id)
    parent = page.get("parent") or {}
    problems = []
    if not same_id(page.get("id"), page_id) or page.get("in_trash") or page.get("archived"):
        problems.append("Page missing or in trash.")
    if parent.get("type") != "data_source_id" or not same_id(parent.get("data_source_id"), cfg["data_source"]):
        problems.append("Page belongs to a different data source.")
    props = page.get("properties") or {}
    title = cfg["title_property"]
    got = props.get(title["name"]) or {}
    if got.get("type") != "title" or got.get("id") != title["id"] or plain(got.get("title")) != bundle["title"]:
        problems.append("Page title, property ID or contents changed.")
    label = cfg.get("marker_property")
    if label:
        got = props.get(label) or {}
        if got.get("type") != "rich_text" or got.get("id") != cfg.get("marker_id") or plain(got.get("rich_text")) != bundle["marker"]:
            problems.append("Archive ID property mismatch.")

    children = client.all_children(page_id)
    actual = [canonical(block) for block in children]
    planned = [canonical(block) for block in expected["children"]]
    if actual != planned:
        problems.append("The content, source, links or originals differ from the approved selection.")
    verified = []
    if not problems:
        by_caption = {plain(item["file"].get("caption")): item["file"] for item in children if item["type"] == "file"}
        for item in bundle["attachments"]:
            caption = plain(file_block(item, uploads[item["part_id"]])["file"]["caption"])
            attached = by_caption.get(caption) or {}
            url = (attached.get("file") or {}).get("url") if attached.get("type") == "file" else None
            if not url:
                problems.append("Missing readable file receipt for a page attachment.")
                break
            try:
                size = item.get("size")
                sha, count = client.readback_file(url, max_bytes=size if size is not None else api.SINGLE_UPLOAD_LIMIT, expect_size=size)
            except api.NotionError as error:
                problems.append("Could not verify page attachment (" + error.code + ")")
                break
            if sha != item["digest"]:
                problems.append("Attachment digest mismatch.")
                break
            verified.append({"part_id": item["part_id"], "filename": item.get("filename"),
                             "sha256": sha, "bytes": count})
    fingerprint = hashlib.sha256(json.dumps(actual, ensure_ascii=False).encode()).hexdigest()
    # Use the known page UUID for links; block readback URLs and upload URLs are temporary credentials.
    url = page.get("url", "")
    host = urlsplit(url).hostname or ""
    if urlsplit(url).scheme != "https" or not (host in ("notion.so", "www.notion.so", "notion.site", "www.notion.com") or host.endswith(".notion.site")):
        url = "https://www.notion.so/" + UUID(str(page_id)).hex
    return problems, fingerprint, url, verified


def find_marker(client, cfg, bundle):
    """A matching title alone does not establish ownership of a remotely created page."""
    marker = bundle["marker"]
    label = cfg.get("marker_property")
    if label:
        page = client.query_marker(cfg["data_source"], label, marker)
    else:
        page = client.query_title(cfg["data_source"], cfg["title_property"]["name"], bundle["title"])
    found = []
    for candidate in page.get("results", []):
        parent = candidate.get("parent") or {}
        if parent.get("type") != "data_source_id" or not same_id(parent.get("data_source_id"), cfg["data_source"]):
            continue
        if label:
            prop = (candidate.get("properties") or {}).get(label) or {}
            matched = prop.get("id") == cfg.get("marker_id") and plain(prop.get("rich_text")) == marker
        else:
            matched = any(canonical(block) == ("paragraph", "Archive ID " + marker)
                          for block in client.all_children(candidate["id"]))
        if matched:
            found.append(str(UUID(candidate["id"])))
    return found
