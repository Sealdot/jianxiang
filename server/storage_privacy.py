"""Local permission checks for the service and its two archive commands."""

import ctypes
import errno
import os
import stat
import sys
from pathlib import Path

_reported_permissions = set()


def protect_new_files():
    # Called at process startup, before service workers can create files.
    previous = os.umask(0o077)
    os.umask(previous | 0o077)


def warn_permissions(path, label):
    try:
        info = path.stat()
    except FileNotFoundError:
        return
    mode = stat.S_IMODE(info.st_mode)
    if mode & 0o077 and (path, mode) not in _reported_permissions:
        _reported_permissions.add((path, mode))
        print(
            f"Permissions warning: {label} {path} has mode {mode:04o}. Other local accounts may have access."
            "Use a private directory with mode 0700.",
            file=sys.stderr, flush=True,
        )


def unused_target(value, message):
    # Resolve the containing directory, preserving a dangling link at the leaf.
    path = Path(value).expanduser()
    path = path.parent.resolve() / path.name
    if os.path.lexists(path):
        raise ValueError(message)
    return path


def publish_restored_directory(stage, destination):
    """Commit a fully verified directory without replacing a competing new target."""
    if os.name == "nt":
        # On Windows rename refuses an existing destination.
        os.rename(stage, destination)
        return
    libc = ctypes.CDLL(None, use_errno=True)
    src, dest = os.fsencode(stage), os.fsencode(destination)
    if sys.platform == "darwin" and hasattr(libc, "renamex_np"):
        result = libc.renamex_np(src, dest, 0x4)  # RENAME_EXCL
    elif sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        result = libc.renameat2(-100, src, -100, dest, 1)  # AT_FDCWD, RENAME_NOREPLACE
    else:
        raise OSError(errno.ENOTSUP, "Atomic restore to a new directory is unavailable.", str(destination))
    if result == 0:
        return
    code = ctypes.get_errno()
    if code in (errno.EEXIST, errno.ENOTEMPTY):
        raise ValueError("Destination already exists. Keep the original directory.")
    raise OSError(code, os.strerror(code), str(destination))


def private_directory(path):
    if not path.is_dir():
        private_directory(path.parent)
        path.mkdir(mode=0o700, exist_ok=True)


LIBRARY_NOTICE = (
    "This unencrypted ZIP contains the full database and readable originals, "
    "including photos, thoughts, recognized text, additional material, earlier versions, model inputs and drafts. "
    "It includes device registrations and token hashes. Configuration, plaintext device tokens, pairing codes and model credentials are excluded. "
    "Secrets in your notes remain visible. Keep the backup private and encrypt it for transfer."
)
