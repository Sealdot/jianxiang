"""Load optional KEY=VALUE settings as data; never execute a configuration file."""

import os
import re
import sys
from pathlib import Path


def load_profile():
    file = os.getenv("JX_ENV_FILE")
    if not file:
        return
    for index, line in enumerate(Path(file).read_text().splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep or not re.fullmatch(r"JX_[A-Z_]+", key):
            raise ValueError(f"Settings line {index} requires a JX_ key and an equals sign")
        value = value.strip()
        if len(value) > 1 and value[0] in ("'", '"') and value[-1] == value[0]:
            value = value[1:-1]
        os.environ.setdefault(key, value)


if __name__ == "__main__":
    load_profile()
    cmd = sys.argv.pop(1) if len(sys.argv) > 1 else "start"
    if cmd == "start":
        from .launch import main

        main()
    elif cmd == "rollback-data":
        from .rollback import restore_legacy

        if len(sys.argv) != 3:
            raise SystemExit("Provide the pre-upgrade backup and a new directory.")
        restore_legacy(*sys.argv[1:])
    elif cmd == "service":
        from .manage import main

        main()
    elif cmd == "pair-code":
        from . import config
        from .auth import owner_key

        config.validate()
        print(owner_key())
    elif cmd in ("check", "backup", "restore", "migrate"):
        import runpy

        sys.argv.insert(1, cmd)
        runpy.run_module("server.archive", run_name="__main__")
    else:
        raise SystemExit("Unknown command.")
