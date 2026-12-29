"""Prepare a local, masked comparison. The coordinator keeps the key private."""
import hashlib
import json
from pathlib import Path
import random
import secrets
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from evidence import Transcript


GROUPS = ("tutorial", "comparison", "case", "opinion", "weak")
GAPS = {"fragment", "unclear_name", "visual", "display"}


def require(value):
    if not value:
        raise ValueError("Incomplete or inconsistent trial")


def digest(value):
    data = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(data.encode()).hexdigest()


def text(value):
    require(isinstance(value, str) and value.strip() and len(value) <= 1000)
    return value


def prepare(data):
    """Freeze exactly one preselected cohort and flip order independently per question."""
    rows, excluded = data["rows"], data["excluded"]
    require(isinstance(excluded, list) and len(set(map(text, excluded))) >= 5)
    require(isinstance(rows, list) and len(rows) == 30)
    groups = {g: [] for g in GROUPS}
    seen, speech_ids, missing = set(excluded), set(), set()
    for row in rows:
        key = text(row["id"])
        require(key not in seen)
        seen.add(key)
        group = row["group"]
        require(group in groups)
        if group == "weak":
            require(row["gap"] in GAPS)
            missing.add(row["gap"])
        # The trial designer writes these before the extractor receives any input.
        for field in ("question", "required", "forbidden", "anchor"):
            text(row[field])
        old = row["old"]
        require(isinstance(old, list) and len(old) <= 3)
        for passage in old:
            text(passage)
        speech = row["speech"]
        src = Transcript(speech, scope=key)
        require(speech and row["anchor"] in "".join(s["words"] for s in speech))
        stamp = digest("".join(s["words"] for s in speech))
        require(stamp not in speech_ids)
        speech_ids.add(stamp)
        groups[group].append((row, src))
    require([len(groups[g]) for g in GROUPS] == [5, 5, 5, 5, 10] and missing == GAPS)
    # The mapping and the marked rubric are never included in the reviewer file.
    rng = random.Random(secrets.randbits(256))
    anonymous, rubric, order = [], [], []
    for group in GROUPS:
        rng.shuffle(groups[group])
        for row, src in groups[group]:
            number = len(order)
            item = f"Q{number+1:02d}"
            new = ["".join(src.resolve(p)["quote"] for p in m["parts"])
                   for m in src.select()["items"]]
            sides = [row["old"], new]
            position = rng.randrange(2)
            if position == 0:
                sides.reverse()
            order.append(position)
            anonymous.append(dict(item=item, question=row["question"], sides=sides))
            rubric.append(dict(item=item, required=row["required"], forbidden=row["forbidden"],
                               anchor=row["anchor"], speech=[dict(start=p["start"], words=p["words"])
                                                             for p in row["speech"]]))
    batch = digest([anonymous, rubric])
    return {"cards": dict(batch=batch, rows=anonymous), "reference": dict(batch=batch, rows=rubric),
            "key": dict(batch=batch, order=order, frozen=digest(data))}


def reveal(key, sheet):
    """Require completed decisions for both sides. Do not infer cost or day-seven results."""
    require(sheet["batch"] == key["batch"] and len(key["order"]) == len(sheet["rows"]) == 30)
    results = []
    for i, side in enumerate(key["order"]):
        decision = sheet["rows"][i]
        require(decision["item"] == f"Q{i+1:02d}" and type(side) is int and side in (0, 1))
        valid, severe, choice = decision["valid"], decision["severe"], decision["prefer"]
        require(isinstance(valid, list) and isinstance(severe, list) and len(valid) == len(severe) == 2)
        require(all(type(v) is bool for v in valid + severe))
        require(choice in ("left", "right", "tie"))
        winner = 3 if choice == "tie" else 2 if ("left", "right")[side] == choice else 1
        results.append([1 if valid[1-side] else 2, 1 if valid[side] else 2, winner, 2 if severe[side] else 1])
    return dict(version=1, blind=results, recall=[[0, 0] for _ in range(10)], checks=[0]*4)


def write(path, value):
    with path.open("x", encoding="utf-8") as f:
        json.dump(value, f, ensure_ascii=False, indent=2)


def main():
    try:
        raw = sys.stdin.buffer.read(32_000_001)
        require(len(raw) <= 32_000_000)
        data = json.loads(raw)
        require(len(sys.argv) == 3)
        action, directory = sys.argv[1], Path(sys.argv[2])
        if action == "prepare":
            files = prepare(data)
            directory.mkdir(mode=0o700, exist_ok=False)
            for name, obj in files.items():
                write(directory / (name + ".json"), obj)
        elif action == "reveal":
            key = json.loads((directory / "key.json").read_text(encoding="utf-8"))
            print(json.dumps(reveal(key, data)))
        else:
            raise ValueError()
    except (ValueError, TypeError, IndexError, KeyError, OSError, RecursionError, OverflowError):
        sys.exit("Check the trial, batch, scores and output folder. No result was accepted.")


if __name__ == "__main__":
    main()
