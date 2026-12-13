"""Paired browser walkthrough. Requires web/dist, npm ci and a local Chrome binary."""
import os
from pathlib import Path
import subprocess
import tempfile
from datetime import datetime, timezone, timedelta

from fixture import ROOT, Service


def run():
    with tempfile.TemporaryDirectory() as tmp, Service(Path(tmp)) as service:
        now = datetime.now(timezone.utc)
        title = "\u300aThe Living River\u300b"
        entries = [
            "Plan: meet the team at the boathouse on Friday",
            title + " Find the old ferry",
            "Bring the blue field notebook",
            "Idea: map the sounds along the towpath",
            "https://example.org/river-trails",
        ]
        for i, raw in enumerate(entries):
            service.capture(raw, at=(now - timedelta(minutes=18 + i*42)).isoformat())
        env = dict(os.environ, TEST_URL=service.base, TEST_KEY=service.owner)
        subprocess.run(["node", "tests/walkthrough.cjs"], cwd=ROOT, env=env, check=True, timeout=90)
        hits = service.api("GET", "/api/search")["items"]
        assert len(hits) == 6, hits
        assert sum(h["timeline"]["category"] == "reading" for h in hits) == 2
        assert sum(h["timeline"]["category"] == "pending" for h in hits) == 1
        print("PASS authenticated timeline, keyboard, mobile width, links, manual sorting and undo")


if __name__ == "__main__":
    run()
