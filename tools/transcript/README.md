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
related = index.focus("标签太宽时怎么更换托架？")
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
| `focus` | A `question` of 1–512 characters and optional `limit`, default 2 | `related` passages containing words from the question. No matching text returns an empty list. |
| `find` | `query` as a string or 1–6 strings, optional `limit`, default 5 | `hits` with nearby context in `parts` and exact highlights in `matches`. Each match is an array of parts in source order. |
| `resolve` | An unmodified `part` from either operation | The validated part and its complete original block in `words`. A stale, malformed or mismatched reference raises `ValueError` in Python. |

Use limits from 1 through 20. For an exact match, use `find`. It includes material that selection ignores. It folds case and character width and skips whitespace. Multiple terms must appear within a 152-code-point span in any order. Duplicate normalized terms count once. Punctuation matters. A query like `8秒` will not match the tail of `18秒` or `3.8秒`. This is literal search with simple decimal guards. It performs no semantic expansion, unit conversion or number parsing across arbitrary formats.

### When the first two passages miss a detail

`focus` looks for pairs of adjacent Chinese characters or whole Latin words, discounts common filler and favors coverage of different words from the question. This is an optional way to locate context. A match can be incomplete, ambiguous or irrelevant. Use `find` for numbers, identifiers, a single character or exact phrases. Neither operation accepts a reference answer. Pass `question` to `preview` to add a separate `related` list without changing `visible`, `folded` or the result of `select`.

## Source fidelity

A part carries a zero-based `block`, its original `start`, the unchanged `quote`, code-point offsets `lo` and `hi` with an exclusive end, and `utf16` as a location and length for native text controls. Offsets are relative to the original block. Join parts in order when a passage crosses blocks. Highlight each part in its own block. A timestamp identifies a block start, never the exact second of a word.

The `id` binds the part to the scope, duration, transcript and offsets. Verify a saved part with `resolve` before display. The digest detects stale references. Keep access control and encryption in the host application. Render transcript strings as text, never as instructions or markup.

## Selection rules and limits

- Cues include conditional actions, ordered steps, contrasts, sequences and measurements. The ranker favors explicit thresholds, parallel actions and repeated units with a comparison basis. It suppresses overlapping excerpts and common calls to action.
- Selection runs on the source alone. It favors a procedure with prerequisites, a comparison on the same basis, an example with its outcome, or an opinion with its reason. Time cuts can split a sentence. The selector looks for neighboring clauses and tries to keep negation, limits, decimals and units together.
- A short continuous explanation can fit in one or two passages. Longer sources are ranked using relationships, repeated terms and boundaries. The first pair of context passages is shown in reading order and a third passage can remain folded. The selector can still miss the part the reader has in mind.
- Treat a passage marked `check_context` as context only. For `check_visual`, verify the image or screen before interpreting a pointer. A source can require other checks even when no flag is present.
- A possible homophone of the second step can surface with `verify_step` after a clear first step. The original spelling stays unchanged. Quantitative passages carry `verify_names_and_units` so the reader can check names, units and scope.
- A passage is capped at 152 code points. Adjacent blocks can form a passage when their starts are at most 45 seconds apart. Long gaps form separate search regions. These are heuristic bounds.
- No eligible evidence returns `insufficient`. Useful statements without recognized cues can still be searched. Recognition errors, ambiguous comparisons, missing visuals and unrelated adjacent sentences can mislead the ranking. Always review the source before drawing conclusions.

## Preview, locate and copy

The standalone preview ties a passage to a library record and the title and URL used for attribution. Keep the same source metadata for both operations. Supply the **current** transcript and scope when copying. Check local access and record availability first. The tool can detect mismatched references within these inputs. It has no access to a live library or its permissions.

```python
from evidence import request

source = dict(scope="library1/fiction-7",
              source=dict(title="Fold a paper boat", url="https://example.org/v/7"),
              speech=[dict(start=12, words="第一步折好一条横线。第二步轻轻按压纸角。第三步翻转整个纸张。")])
card = request(dict(source, action="preview", query="纸角"))
# Show the first two suggestions, keep the third in card["folded"].
refs = card["hits"][0]["matches"][0]
out = request(dict(source, action="quote", parts=refs))
assert out["markdown"].startswith("> 纸角")
assert out["start"] == 12
```

Use `visible` (up to two items), `folded` (up to one), `state` and optional search `hits` from the preview. The reader can still find words when `state` is `insufficient`. Give `quote` a contiguous list of preview parts and optionally `selection: [start, end]` in code points relative to that passage, end exclusive. Use the separate `markdown` field to paste into Obsidian. The rest of the response contains context for navigation, including the first selected block, its start in seconds, its text and the initial UTF-16 highlight. The time is the block start. Use the original HTTPS URL without credentials or tracking tokens. No file is written.

### When a detail is separated from its explanation

Use `Transcript(speech, scope=...).overview()` for the two-card reading view, also available via `preview`. The input is the same transcript that `select` uses. No title, question, sample type, previous excerpts or grading criteria participate in the automatic ranking.

- The selector considers a concrete action and its outcome together. For a recommendation, it looks for the reason and any qualification or exception. Repeated terms help link passages. A shared word is only a clue. The speaker may have changed subjects.
- The overview can retain a continuous stretch through a gap between the top picks. For a more scattered explanation, either card may show two separately cited passages separated by ` … `. The separator counts towards the 152-character card limit. Read `lines` for display only. Use the matching entry in `visible` and its optional `following` for source navigation. Each has independent `parts` and `review` fields.
- Copy each passage separately. An ellipsis is display punctuation. It has no source offset. Never submit concatenated parts from different locations for a quote. When extraction yields nothing, `lines` and `visible` are empty. The Chinese `notice` is interface text, with no source or factual status.
- The two-card overview can still omit a prerequisite, an intervening step or an exception, especially in long and multi-topic recordings. Compare the transcript before acting on a claim. The ranker does not infer causality or verify truth.

## Run a local masked comparison

Keep trials outside the repository in a private folder. Use a fresh sample without the development set. Select and label it before computing either side. Have a different reader judge the passages. This protocol tests text extraction only.

1. Prepare a UTF-8 JSON object with an `excluded` array of IDs for all calibration and development material (at least five) and 30 preselected `rows`. Include five each of `tutorial`, `comparison`, `case`, `opinion` and ten `weak` examples. Weak examples must cover `fragment`, `unclear_name`, `visual` and `display` in the `gap` field.
2. Each row has an opaque unique `id`, `group`, timestamped `speech`, a `question`, the `required` facts or uncertainty, `forbidden` inferences, a literal `anchor` in the source, and `old` with up to three original excerpts. Keep an empty list when there was no prior excerpt. Include the same evidence and space for either side.
3. Run `python3 -IBS blind.py prepare trial < cohort.json` once. This rejects duplicate IDs, identical texts, IDs on the supplied exclusion list and missing strata. Keep the frozen inputs and `key.json` separate from the reader. Only use `cards.json` and `reference.json` with [the local review page](blind.html). Both contain private text. The page accepts them locally and performs no network requests.
4. The reader sees the first two display lines on each side. A missing prior excerpt stays empty. A new extraction that abstains shows its interface notice. Read each pair for 15 seconds, recall both answers and check the transcript. Mark both sides for usefulness and serious errors, then choose a preferred side or tie. A main answer needs all required facts, conditions, correct quantities and attribution. For weak material, reward appropriate restraint. Save progress between items before closing. Resume with the same cards, reference and progress file.
5. The coordinator runs `python3 -IBS blind.py reveal trial < scores.json > reviewed.json` after all 30 decisions. The four columns give old and new validity (1 passes, 2 fails), preference (1 old, 2 new, 3 tie) and serious new errors (1 absent, 2 present). Costs and day-seven recall stay unscored. Evaluate these separately.

This is a local assessment aid. A reviewer with access to the key or a participant in development is unsuitable for an independent trial. The tool cannot verify the quality or independence of the submitted cohort.
