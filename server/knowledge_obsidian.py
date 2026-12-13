"""Obsidian vault archive helpers — fixed path contract.

The server never sees a filesystem path: the Mac registers an opaque vault id,
the paired device id and a display name only. Layout inside the vault is fixed:

    [<subdir>/]Jianxiang Archive/<operation uuid lowercase>/<note_name>.md
    [<subdir>/]Jianxiang Archive/<operation uuid lowercase>/attachments/<part_id>-<name>

Markdown links are vault-relative `attachments/<part_id>-<name>` with every
path segment percent-encoded, so Chinese names, spaces and '#' resolve. The
receipt is verified strictly: every expected part exactly once, right path,
right sha256 — missing, extra, duplicated or altered entries all fail.
"""

from __future__ import annotations

import hashlib
import json
import re
from urllib.parse import quote

_BAD = re.compile(r'[\\/:*?"<>|\x00-\x1f]')
_DOTS = re.compile(r"^\.+$")
_LINK_BAD = re.compile(r"[\[\]\r\n]")
MIME_EXT = {
    "image/jpeg": ".jpg", "image/png": ".png", "image/gif": ".gif",
    "image/webp": ".webp", "image/tiff": ".tiff", "image/heic": ".heic",
    "image/heif": ".heif", "image/bmp": ".bmp", "image/avif": ".avif",
    "video/mp4": ".mp4", "video/quicktime": ".mov", "video/webm": ".webm",
    "video/x-m4v": ".m4v", "application/pdf": ".pdf", "text/plain": ".txt",
}
ARCHIVE_DIR = "Jianxiang Archive"


def safe_name(value: str, default: str = "Untitled") -> str:
    """A vault-safe file stem: no separators, dot-files or control chars."""
    clean = " ".join(_BAD.sub(" ", (value or "").strip()).split()).strip(" .")
    name = clean.encode("utf-8")[:140].decode("utf-8", "ignore").strip(" .")
    return name or default


def valid_subdir(value: str) -> str:
    """Display-level guard: the configured subdirectory stays inside the vault.

    The authoritative path check happens on the Mac against the resolved
    bookmark; the server only keeps a display string and must never pass a
    traversal-looking value through."""
    value = (value or "").strip().replace("\\", "/").strip("/")
    parts = [p for p in value.split("/") if p]
    if any(p in (".", "..") or _DOTS.match(p) for p in parts):
        raise ValueError("Invalid subdirectory.")
    return "/".join(parts)


def operation_dir(operation_id: str) -> str:
    return f"{ARCHIVE_DIR}/{str(operation_id).lower()}"


def attachment_leaf(part_id: str, filename: str, mime: str) -> str:
    """Unique leaf inside the operation's attachments/ folder. The stable
    source_part_id prefix keeps identical digests/names on separate parts
    from colliding."""
    base = safe_name(filename or "Original")
    if "." not in base and mime in MIME_EXT:
        base += MIME_EXT[mime]
    return f"{hashlib.sha256(part_id.encode()).hexdigest()[:24]}-{base}"


def attachment_path(operation_id: str, part_id: str, filename: str, mime: str) -> str:
    return f"{operation_dir(operation_id)}/attachments/{attachment_leaf(part_id, filename, mime)}"


def attachment_link(part_id: str, filename: str, mime: str) -> str:
    """Vault-relative link usable from the note in the same directory; every
    segment is percent-encoded so spaces, '#' and non-ASCII names resolve."""
    leaf = attachment_leaf(part_id, filename, mime)
    return "attachments/" + "/".join(quote(seg, safe="") for seg in leaf.split("/"))


def note_name(title: str, record_id: str) -> str:
    return f"{safe_name(title)}-{record_id[:8]}.md"


def note_path(operation_id: str, name: str) -> str:
    return f"{operation_dir(operation_id)}/{name}"


def display_text(value: str) -> str:
    """Link display text cannot contain [ ] or newlines."""
    text = _LINK_BAD.sub(" ", (value or "").strip())
    return " ".join(text.split()) or "Original"


def _yaml_scalar(text: str) -> str:
    return json.dumps(text, ensure_ascii=False)


def markdown(bundle: dict, operation_id: str) -> str:
    """Frozen note body. YAML carries the stable jianxiang marker; the body
    keeps the selected original words verbatim and links attachments with
    vault-relative, percent-encoded paths resolvable by Obsidian."""
    ref = bundle["ref"]
    front = [
        "---",
        f"jianxiang: {_yaml_scalar(bundle['marker'])}",
        f"jianxiang_record: {_yaml_scalar(ref['kind'] + ':' + ref['id'])}",
        f"jianxiang_version: {ref['version']}",
        f"captured: {_yaml_scalar(bundle['captured_at'])}",
        f"source: {_yaml_scalar(bundle['source'])}",
    ]
    if bundle.get("tags"):
        quoted = ", ".join(_yaml_scalar(t) for t in bundle["tags"])
        front.append(f"tags: [{quoted}]")
    front += ["---", "", f"# {bundle['title']}", ""]
    body = []
    for piece in bundle["words"]:
        body += [f"## {piece['label']}", "", piece["text"], ""]
    if bundle["links"]:
        body += ["## Source", ""]
        body += [f"- {u}" for u in bundle["links"]] + [""]
    if bundle.get("clue"):
        body += ["## Personal clue", "", bundle["clue"], ""]
    if bundle["attachments"]:
        body += ["## Attachments", ""]
        for a in bundle["attachments"]:
            link = attachment_link(a["part_id"], a.get("filename"), a.get("mime"))
            body += [f"- [{display_text(a.get('filename') or 'Original')}]({link})"]
        body += [""]
    return "\n".join(front + body)


def attachment_manifest(bundle: dict, operation_id: str) -> list:
    """What the Mac must write: vault-relative path + expected sha256, one
    entry per selected part — same digests or filenames stay distinct."""
    return [
        {
            "part_id": a["part_id"],
            "digest": a["digest"],
            "path": attachment_path(operation_id, a["part_id"], a.get("filename"), a.get("mime")),
            "filename": a.get("filename") or "Original",
            "mime": a.get("mime"),
            "size": a.get("size"),
        }
        for a in bundle["attachments"]
    ]


def verify_receipt(payload: dict, receipt: dict, subdir: str = "") -> list:
    """Strict comparison of the Mac's read-back report with the frozen payload.
    Every expected part must appear exactly once, at its fixed relative path,
    with byte-identical sha256. Missing, extra, duplicated, rewritten or
    misplaced entries are all reported; nothing is half-accepted."""
    problems = []
    prefix = (subdir + "/") if subdir else ""
    expected_note = prefix + payload["note_path"]
    note = receipt.get("note") or {}
    if note.get("path") != expected_note:
        problems.append(f"Unexpected note path. Expected {expected_note}")
    if note.get("sha256") != hashlib.sha256(payload["markdown"].encode("utf-8")).hexdigest():
        problems.append("Note verification failed.")

    expected = {prefix + a["path"]: a for a in payload["attachments"]}
    seen_paths = set()
    for entry in receipt.get("files") or []:
        path, sha = entry.get("path"), entry.get("sha256")
        digest = entry.get("digest")
        if path in seen_paths:
            problems.append(f"Duplicate receipt path: {path}")
            continue
        seen_paths.add(path)
        want = expected.get(path)
        if want is None:
            problems.append(f"Unselected file in receipt: {path}")
            continue
        if digest != want["digest"] or sha != want["digest"]:
            problems.append(f"Attachment {want['filename']} failed verification")
    for path, want in expected.items():
        if path not in seen_paths:
            problems.append(f"Attachment {want['filename']} was not verified")
    return problems
