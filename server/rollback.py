"""Restore a pre-migration v1 snapshot into a new directory for the previous binary."""

import hashlib
import json
import re
import sqlite3
import shutil
import tempfile
from pathlib import Path
from zipfile import ZipFile
from .storage_privacy import protect_new_files, publish_restored_directory, unused_target


def restore_legacy(archive, dest):
    protect_new_files()
    dest = unused_target(dest, "Restore the old version into a new directory.")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as area, ZipFile(archive) as z:
        stage = Path(area) / "legacy"
        (stage / "files").mkdir(parents=True)
        manifest = json.loads(z.read("legacy.json"))
        if manifest["schemaVersion"] != 0:
            raise ValueError("Select a pre-upgrade backup.")
        with (
            z.open("library.sqlite3") as src,
            (stage / "library.sqlite3").open("xb") as out,
        ):
            shutil.copyfileobj(src, out)
        with sqlite3.connect(stage / "library.sqlite3") as db:
            if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                raise ValueError("Old library verification failed.")
            digests = {r[0] for r in db.execute("SELECT digest FROM files")}
        if set(manifest["files"]) != digests:
            raise ValueError("Incomplete file list.")
        for digest in digests:
            if not re.fullmatch("[a-f0-9]{64}", digest):
                raise ValueError("Invalid file checksum.")
            h = hashlib.sha256()
            with (
                z.open("files/" + digest) as src,
                (stage / "files" / digest).open("xb") as dst,
            ):
                while chunk := src.read(1024 * 1024):
                    dst.write(chunk)
                    h.update(chunk)
            if h.hexdigest() != digest:
                raise ValueError("Original failed verification.")
        publish_restored_directory(stage, dest)
    print("Restored pre-upgrade data. Open it with the earlier version.", dest)
