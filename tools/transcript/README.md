# Transcript evidence

A small Python module for extracting **verbatim passages** from existing timestamped Mandarin transcripts. It selects evidence for review, finds literal phrases across the full transcript, and takes the reader back to the original text. It never generates a claim or a transcript.

Requires Python 3.9 or newer. Uses only the standard library. No model, keys, network connection, installation, or database required.

## Run locally

Run these commands from this folder. The examples and tests are fictional.

```sh
python3 -IBS test_evidence.py
python3 -IBS evidence.py <<'JSON'
{"scope":"fiction-7","speech":[{"start":0,"words":"第一步画出纸样。第二步沿线剪下两个圆片。"},{"start":12,"words":"如果纸张厚度超过 0.8 毫米，就先换一把剪刀。"}]}
JSON
```

The CLI takes one UTF-8 JSON object on standard input and prints one JSON result. Use a pipe when handling private text. The result includes verbatim content. Avoid shell arguments, logs and shared terminals for real recordings. Invalid requests return exit code 2 with a generic error.

## Python example

```python
from evidence import Transcript

speech = [
    {"start": 0, "words": "先检查开关，再安装纸卷。"},
    {"start": 7, "words": "如果标签宽度超过 36 毫米，就更换托架。"},
]
index = Transcript(speech, scope="fiction-8", ms=18000)
selection = index.select(limit=2)
hits = index.find(["宽度", "36毫米"])
part = hits[0]["matches"][1][0]
source = index.resolve(part)
assert source["words"][source["lo"]:source["hi"]] == "36 毫米"
assert source["start"] == 7
```

## Request contract

Each request includes the same source snapshot. Supply an opaque, record-specific `scope` to distinguish identical text in different libraries or records. An empty scope is for one-off use. The optional `ms` is the full duration in milliseconds. Changing either field invalidates saved references.

`speech` is a chronological array of objects holding integer `start` values in seconds and nonblank `words` strings. Multiple blocks can share a time. An empty array is valid. The module ignores unrelated fields such as a title or previous picks. Each request supports up to 4,096 blocks and 100,000 source code points. CLI input is capped at 2,000,000 bytes.

| Action | Arguments | Result |
|---|---|---|
| `select` (default) | Optional `limit`, default 3 | `state` of `evidence` or `insufficient` and a ranked `items` list. Each item has `signals`, `review` and ordered `parts`. |
| `find` | `query` as a string or 1–6 strings, optional `limit`, default 5 | `hits` with nearby context in `parts` and exact highlights in `matches`. Each match is an array of parts in source order. |
| `resolve` | An unmodified `part` from either operation | The validated part and its complete original block in `words`. A stale, malformed or mismatched reference raises `ValueError` in Python. |

Use limits from 1 through 20. Search includes material that selection ignores. It folds case and character width and skips whitespace. Multiple terms must appear within a 152-code-point span in any order. Duplicate normalized terms count once. Punctuation matters. A query like `8秒` will not match the tail of `18秒` or `3.8秒`. This is literal search with simple decimal guards. It performs no semantic expansion, unit conversion or number parsing across arbitrary formats.

## Source fidelity

A part carries a zero-based `block`, its original `start`, the unchanged `quote`, code-point offsets `lo` and `hi` with an exclusive end, and `utf16` as a location and length for native text controls. Offsets are relative to the original block. Join parts in order when a passage crosses blocks. Highlight each part in its own block. A timestamp identifies a block start, never the exact second of a word.

The `id` binds the part to the scope, duration, transcript and offsets. Verify a saved part with `resolve` before display. The digest detects stale references. Keep access control and encryption in the host application. Render transcript strings as text, never as instructions or markup.

## Selection rules and limits

- Cues include conditional actions, ordered steps, contrasts, sequences and measurements. The ranker favors explicit thresholds, parallel actions and repeated units with a comparison basis. It suppresses overlapping excerpts and common calls to action.
- A possible homophone of the second step can surface with `verify_step` after a clear first step. The original spelling stays unchanged. Quantitative passages carry `verify_names_and_units` so the reader can check names, units and scope.
- A passage is capped at 152 code points. Adjacent blocks can form a passage when their starts are at most 45 seconds apart. Long gaps form separate search regions. These are heuristic bounds.
- No eligible evidence returns `insufficient`. Useful statements without recognized cues can still be searched. Recognition errors, ambiguous comparisons, missing visuals and unrelated adjacent sentences can mislead the ranking. Always review the source before drawing conclusions.
