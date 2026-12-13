"""Identify the shipping source tree, without data, credentials or build products."""

import hashlib
from functools import lru_cache
from pathlib import Path
from .config import ROOT


@lru_cache(maxsize=1)
def manifest():
    patterns = [
        "server/*.py",
        "server/requirements.txt",
        "web/src/*",
        "web/package*.json",
        "web/tsconfig.json",
        "web/vite.config.ts",
        "web/index.html",
        "apple/*/*.swift",
        "apple/*/Info.plist",
        "apple/*.entitlements",
        "apple/project.yml",
        "apple/Jianxiang.xcodeproj/project.pbxproj",
        "tools/ocr/*.swift",
        "tools/semantic/*.swift",
        "scripts/*",
        "config/*.example",
        "config/schema.json",
        ".env.example",
        "apple/Jianxiang.xcodeproj/xcshareddata/xcschemes/*.xcscheme",
    ]
    files = {}
    for pattern in patterns:
        for path in sorted(ROOT.glob(pattern)):
            if path.is_file():
                files[path.relative_to(ROOT).as_posix()] = hashlib.sha256(
                    path.read_bytes()
                ).hexdigest()
    digest = hashlib.sha256()
    for name, value in sorted(files.items()):
        digest.update(name.encode() + b"\0" + value.encode() + b"\n")
    return digest.hexdigest(), files
