"""Run with python tests/test_timeline.py. Uses isolated, authenticated libraries."""
import tempfile
import unittest
from pathlib import Path
from fixture import Service, uid

BOOK = "\u300aRiver Walks\u300b"


class TimelineTests(unittest.TestCase):
    def setUp(self):
        run = tempfile.TemporaryDirectory()
        self.addCleanup(run.cleanup)
        self.s = self.enterContext(Service(Path(run.name)))
        self.call = self.s.api

    def read(self, key):
        return self.call("GET", f"/api/items/{key}/timeline")

    def change(self, key, version, status=200, **fields):
        return self.call("PUT", f"/api/items/{key}/timeline", {"revision":version, **fields}, status)

    def test_rule_matrix(self):
        # 60 deterministic examples, not an accuracy estimate on personal data.
        for i in range(10):
            for raw, expected in [
                (f"{BOOK} chapter {i}", "reading"),
                (f"Idea: change number {i}", "idea"),
                (f"Plan: train at 12:0{i}", "plan"),
                (f"https://example.org/articles/{i}", "reference"),
                (f"Loose end {i}", "pending"),
                (f"{BOOK} and \u300aLake {i}\u300b", "pending"),
            ]:
                with self.subTest(text=raw):
                    key = self.s.capture(raw)
                    result = self.read(key)
                    self.assertEqual(result["category"], expected)
                    self.assertFalse(result["manual"])
                    self.assertTrue(0 < len(result["summary"]) <= 40)
                    if expected == "plan":
                        self.assertEqual(result["summary"], f"train at 12:0{i}")
                    if expected == "pending" and BOOK in raw:
                        self.assertFalse(result["related"])
        self.assertEqual(self.read(self.s.capture("x" * 41))["summary"], "x" * 39 + "…")
        for marker, expected in [("\u60f3\u6cd5\uff1a", "idea"), ("\u8ba1\u5212\uff1a", "plan")]:
            self.assertEqual(self.read(self.s.capture(marker + "text"))["category"], expected)

    def test_cards_links_and_undo(self):
        key = self.s.capture(BOOK + " on the bridge")
        target = self.s.capture(BOOK + " again")
        def card(kind):
            capture = self.s.create("link", "https://example.org/" + kind)
            return self.call("PUT", "/api/captures/" + capture["id"] + "/confirm",
                             {"title":"River Walks", "kind":kind})["id"]
        book = card("book")
        self.assertEqual({r["id"]:r["relation"] for r in self.read(key)["related"]},
                         {target:"exact", book:"exact"})
        other = card("other")
        self.assertEqual({r["id"] for r in self.read(key)["related"] if r["relation"] == "suggested"},
                         {book, other})
        link = dict(kind="items", id=target)
        hidden = self.change(key, 0, target=dict(link, action="hide"))
        self.assertNotIn(target, [r["id"] for r in hidden["related"]])
        self.assertEqual(self.change(key, 1, target=dict(link, action="link"))["related"][0]["relation"], "confirmed")
        reset = self.change(key, 2, target=dict(link, action="reset"))
        self.assertEqual(next(r for r in reset["related"] if r["id"] == target)["relation"], "exact")
        self.s.op("items", target, 1, {"deleted":1})
        self.assertNotIn(target, [r["id"] for r in self.read(key)["related"]])

    def test_weak_match_stays_a_suggestion(self):
        key = self.s.capture("Idea: wetlands on the shore")
        other = self.s.capture("Visit wetlands before sunset")
        links = self.read(key)["related"]
        self.assertEqual([(l["id"], l["relation"]) for l in links], [(other, "suggested")])
        self.assertEqual(self.read(other)["category"], "pending")

    def test_order_and_pending_before_limit(self):
        ids = [self.s.capture("Loose", f"2026-01-0{i}T08:00:00Z") for i in (1, 2)]
        for i in range(3, 8):
            self.s.capture("Plan: dinner", f"2026-01-0{i}T08:00:00Z")
        self.s.thought("Legacy")
        url = "/api/search?pending=true&limit=1"
        first = self.call("GET", url)
        self.assertTrue(first["more"])
        self.assertEqual(first["items"][0]["id"], ids[1])
        self.assertEqual(first["items"][0]["timeline"], self.read(ids[1]))
        self.assertEqual(self.call("GET", url+"&offset=1")["items"][0]["id"], ids[0])
        self.change(ids[1], 0, category="keep")
        self.assertFalse(self.call("GET", url)["more"])
        self.assertEqual(self.change(ids[1], 1, category=None)["category"], "pending")

    def test_source_preservation_restart_and_concurrency(self):
        raw = "  One thought,\nfirst draft.  "
        key = self.s.capture(raw)
        url = "/api/items/" + key
        before = self.call("GET", url)
        self.assertEqual(before["timeline"]["summary"], "One thought")
        self.assertEqual(before["parts"][0]["text"], raw)
        self.change(key, 0, category="idea")
        self.change(key, 0, status=409, category="plan")
        self.s.stop()
        self.s.start()
        after = self.call("GET", url)
        self.assertEqual(after["timeline"]["category"], "idea")
        self.assertTrue(after.pop("timeline")["manual"])
        before.pop("timeline")
        self.assertEqual(before, after)
        self.s.capture("Plan: ferry", key=key, version=1)
        self.assertEqual(self.read(key)["category"], "idea")
        self.assertEqual(self.change(key, 1, category=None)["category"], "plan")

    def test_authorization_and_scope(self):
        key = self.s.capture("Private")
        path = f"/api/items/{key}/timeline"
        self.assertEqual(self.s.http("GET", path)[0], 401)
        self.call("PUT", path, {"revision":0,"category":"plan"}, 409, headers={"X-JX-Library":uid()})
        self.call("GET", path, status=409, headers={"X-JX-Instance":uid()})
        self.change(key, 0, status=422, category="pending")
        self.change(key, 0, status=422, target={"kind":"items", "id":key, "action":"link"})
        self.change(key, 0, status=404, category="plan", target={"kind":"items", "id":uid(), "action":"link"})
        self.assertEqual(self.read(key)["revision"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
