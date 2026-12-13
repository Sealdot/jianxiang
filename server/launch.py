import argparse
import os
import secrets
import socket

import uvicorn


def main():
    parser = argparse.ArgumentParser(description="Jianxiang single-user library")
    parser.add_argument("--lan", action="store_true", help="Allow other devices on the local network to pair")
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    host = "0.0.0.0" if args.lan else "127.0.0.1"
    print(f"Jianxiang library  http://127.0.0.1:{args.port}", flush=True)
    from . import config
    from .auth import owner_key
    config.validate()
    import sys
    if sys.stdout.isatty(): print("Pairing code  "+owner_key(),flush=True)
    else: print("Run ./scripts/library pair-code locally to see your pairing code.",flush=True)
    if args.lan:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            try:
                s.connect(("192.0.2.1", 9))
                ip = s.getsockname()[0]
            except OSError:
                ip = "<Mac LAN address>"
        print(f"iPhone URL  http://{ip}:{args.port}", flush=True)
    uvicorn.run("server.main:app", host=host, port=args.port, access_log=False, proxy_headers=False)


if __name__ == "__main__":
    main()
