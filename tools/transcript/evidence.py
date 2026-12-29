"""Offline extractive evidence for time-stamped speech. Python 3.9+, standard library."""
import bisect
import hashlib
import json
import re
import sys
import unicodedata
from collections import Counter, defaultdict
from typing import NamedTuple
from urllib.parse import urlsplit


# Public offsets refer to the *unchanged* input words, not to normalized text.
MAX_CHARS = 100_000
MAX_WINDOW = 152
MAX_GAP = 45
MAX_BLOCKS = 4096
_BREAK = re.compile(r"[。！？；;!?\n]|(?<!\d)\.(?!\d)")
_NUM = r"(?<![\d.．])\d{1,16}(?:[,，]\d{3}){0,4}(?:[.．]\d{1,12})?"
_UNIT = (r"个百分点|%|％|‰|万元|亿元|美元|港元|欧元|元|块钱|小时|分钟|毫秒|秒|天|周|个月|"
         r"公里|千米|厘米|毫米|米|公斤|千克|毫克|克|毫升|升|度|℃|°C|倍|次|笔|台|人|个|条|张|份|遍|页|套|组|件|"
         r"(?:[kmgt]i?b(?:/s)?|mbps|gbps|kwh|fps|mhz|ghz|ms|kg|ml)(?![a-z])")
_QUANTITY = re.compile(r"(?:[¥￥$€]\s*" + _NUM + r"|" + _NUM + r"\s*(?:" + _UNIT + r"))", re.I)
_STEP = re.compile(r"第\s*([一二三四五六七八九十两\d]{1,3})\s*(步|部|阶段|环节)")
_CONDITION = re.compile(
    r"(?:如果|只要|一旦|除非|当(?=.{1,26}时)|超过|高于|低于|大于|小于|达到|不足|上限|满了)"
    r"[^。！？；\n]{0,40}?(?:就|则|才|需要|自动|立即|必须|不要|不能|应当|应先|可以|停止|切换|暂停|关闭|改用|改成)")
_CONTRAST = re.compile(r"不等于|不代表|不意味着|而非|而不是|未必|关键区别|区别在于|不同之处|取决于|前提是|原因在于")
_SEQUENCE = re.compile(r"(?:首先|先)(?!生)[^。！？；\n]{2,45}?(?:然后|再|接着|最后)")
# A timestamp boundary may occur in "do not", a decimal or a duration.
# Reserve room for the full qualifier even when the ASR split inside it.
_QUALIFIER = re.compile(
    r"并不是|从来不|不建议|不能够|绝不要|千万别|不需要|不可以|不得不|不应该|不一定|不超过|不低于|"
    r"最多|至少|多于|少于|大约|大概|不到|接近|最高|最低|上限|下限|可能|严禁|禁止|避免|"
    r"不能|不应|不可|不要|不会|并不|无需|不再|没法|不是|没有|从不|绝不|无法|切勿|不用|未必|不能说|"
    r"并非|而非|不是说|从未|没有必要|别|不|非|未|没|无")
_RELATION = re.compile(r"相比之下|对比之下|相比|比起|区别在于|差距在于|分别是|更适合|前者|后者|而另一")
_OUTCOME = re.compile(r"举个例子|举个简单|我当时|有一次|后来发现|最后发现|结果发现|最终发现|实际效果")
_REASON = re.compile(r"我的观点|我认为|我觉得|我的建议|根本原因|原因是|原因在于|之所以|关键是|所以我|我建议")
_ORDER = re.compile(r"首先|然后(?:把|将|再|我们|点击|打开|选择)|接下来(?:把|将|再|我们|点击|打开|选择)")
_CLAUSE = re.compile(r"[。，、！？；：;,:!?\n]|(?<!\d)\.(?!\d)")
_NOISE = re.compile(r"点赞|点个赞|求关注|关注我|关注一下|私信|小黄车|购物车|点击头像|加微|粉丝群|扫码|橱窗|限时抢|点链接|评论区扣|购买我们的|加群领取|点击下方")
_HOLLOW = re.compile(r"^(?:大家好|好啦|接下来|呃|啊|嗯|这个|那个|就是|这样|那样|我们|你们|今天|说一下|介绍|请看|看这里|是|第[一二三四五六七八九十\d]+步|[，。、：,:！!？?；;\s])+$")
_MEASURE_REVIEW = "verify_names_and_units"
_BASIS = re.compile(r"同一|相同|各自|分别|每[天周月年次个]|[一二两三\d]个?[月周天年]|用时|用了|耗时|花了|花费|平均|总计|合计|实测|预算|单价|成本|费用")


def _json(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":"))


def _fold(s):
    # Folding one code point at a time allows expansions while retaining original offsets.
    return "".join(unicodedata.normalize("NFKC", c).casefold() for c in s if not c.isspace())


def _utf16(s):
    return len(s.encode("utf-16-le")) // 2


def _require(valid):
    if not valid:
        raise ValueError("invalid transcript, query, or evidence reference")


def _limit(n):
    _require(type(n) is int and 1 <= n <= 20)
    return n


class Cue(NamedTuple):
    lo: int
    hi: int
    kind: str
    score: int


class Transcript:
    """Immutable source snapshot. Pass a different scope for different records/libraries."""

    def __init__(self, speech, *, scope="", ms=None):
        _require(isinstance(scope, str) and len(scope) <= 512)
        _require(ms is None or (type(ms) is int and ms > 0))
        _require(isinstance(speech, list) and len(speech) <= MAX_BLOCKS)
        rows, positions, cuts, size = [], [], [0], 0
        prior = 0
        for entry in speech:
            _require(isinstance(entry, dict))
            t, w = entry.get("start"), entry.get("words")
            _require(type(t) is int and prior <= t and (ms is None or t * 1000 < ms))
            _require(isinstance(w, str) and 0 < len(w) <= MAX_CHARS and w.strip())
            _require(size + len(w) <= MAX_CHARS)
            if rows and t - prior > MAX_GAP:
                cuts.append(size)
            rows.append((t, w))
            positions.append(size)
            size += len(w)
            prior = t

        self._rows = tuple(rows)
        self._starts = tuple(positions)
        self._text = "".join(w for t, w in rows)
        self._regions = tuple(zip(cuts, cuts[1:] + [size])) if rows else ()
        self._revision = hashlib.sha256(_json(["speech-v1", scope, ms, rows]).encode()).digest()
        self._stops = sorted({0, size, *positions, *(m.end() for m in _BREAK.finditer(self._text))})
        self._clauses = [m.end() for m in _CLAUSE.finditer(self._text)]
        self._cues = tuple(self._signals())
        self._steps = sorted(c.lo for c in self._cues if c.kind in ("step", "possible_step"))
        self._joins = set(positions) - set(cuts)
        self._hard = set(cuts) | {size} | {m.end() for m in _BREAK.finditer(self._text)}
        self._cuts = cuts[1:]

    def _part(self, block, lo, hi):
        _require(type(block) is int and 0 <= block < len(self._rows))
        t, words = self._rows[block]
        _require(type(lo) is int and type(hi) is int and 0 <= lo < hi <= len(words))
        key = hashlib.sha256(self._revision + _json([block, lo, hi]).encode()).hexdigest()
        return dict(id=key, block=block, start=t, lo=lo, hi=hi,
                    utf16=[_utf16(words[:lo]), _utf16(words[lo:hi])], quote=words[lo:hi])

    def _parts(self, a, b):
        # Split an interval back into real blocks. No inserted punctuation or invented timing.
        parts = []
        k = bisect.bisect_right(self._starts, a) - 1
        while k < len(self._rows) and self._starts[k] < b:
            offset = self._starts[k]
            length = len(self._rows[k][1])
            parts.append(self._part(k, max(0, a - offset), min(length, b - offset)))
            k += 1
        return parts

    def resolve(self, part):
        """Rebuild a reference, reject stale or altered fields, and show its original block."""
        _require(isinstance(part, dict))
        src = self._part(part.get("block"), part.get("lo"), part.get("hi"))
        _require(_json(src) == _json(part))
        return dict(src, words=self._rows[src["block"]][1])

    def _measurement(self, units, a, b):
        # A repeated unit signals a possible side-by-side comparison. Numeric
        # labels alone do not outrank a concrete condition or a procedure.
        repeated = any(n > 1 for n in Counter(units).values())
        return Cue(a, b, "quantity", 9 if repeated else 4 + min(len(units) - 1, 2) * 2)

    def _signals(self):
        for a, b in self._regions:
            for pattern, kind, weight in (
                (_CONDITION, "condition", 8),
                (_CONTRAST, "distinction", 10),
                (_SEQUENCE, "sequence", 10),
                (_RELATION, "comparison", 9),
                (_OUTCOME, "case", 9),
                (_REASON, "reason", 8),
                (_ORDER, "procedure", 8),
            ):
                for m in pattern.finditer(self._text, a, b):
                    # A stated threshold and a parallel two-action procedure
                    # have more structure than a generic "if" or "then".
                    bonus = 0
                    if kind == "condition" and _QUANTITY.search(m.group()):
                        bonus = 3
                    if kind == "sequence":
                        phrase = self._text[m.start():min(b, m.end() + 3)]
                        if re.match(r"(?:首先|先)\s*([一-龥]).+(?:再|然后|接着|最后)\s*\1", phrase):
                            bonus = 2
                    yield Cue(*m.span(), kind, weight + bonus)

            first = None
            for m in _STEP.finditer(self._text, a, b):
                number = _fold(m.group(1))
                if m.group(2) == "部":
                    # Some speech engines confuse these homophones. Never rewrite either.
                    if number not in ("二", "2") or first is None or m.start() - first > 900:
                        continue
                    kind = "possible_step"
                else:
                    kind = "step"
                    if number in ("一", "1") and m.group(2) == "步":
                        first = m.start()
                yield Cue(*m.span(), kind, 11)

            # Cluster nearby measurements. Keep the workload, units and comparison together.
            start = end = None
            units = []
            for m in _QUANTITY.finditer(self._text, a, b):
                if start is not None and (
                        m.start() - end > 38 or m.end() - start > 88
                        or _BREAK.search(self._text, end, m.start())
                        or bisect.bisect_left(self._starts, end) != bisect.bisect_right(self._starts, m.start())):
                    yield self._measurement(units, start, end)
                    start, units = None, []
                if start is None:
                    start = m.start()
                end = m.end()
                units.append(_fold(re.sub(_NUM, "", m.group())))
            if start is not None:
                yield self._measurement(units, start, end)

    def _window(self, lo, hi, kind=""):
        # A cue may cross block boundaries. Only the edges use punctuation / block cuts.
        a = self._stops[bisect.bisect_right(self._stops, lo) - 1]
        b = self._stops[bisect.bisect_left(self._stops, hi)]
        # Speech engines sometimes end a block immediately after a heading
        # or conditional. Follow the next block only for an unfinished cue.
        if (kind in ("step", "possible_step", "condition", "sequence") and b in self._joins
                and self._text[hi:b].strip("，,：: ") in ("", "自动", "立即", "马上", "需要", "先", "再")
                and not _STEP.match(self._text, b)):
            b = self._stops[bisect.bisect_right(self._stops, b)]
        if kind in ("step", "possible_step"):
            a = lo
            next_step = bisect.bisect_right(self._steps, lo)
            if next_step < len(self._steps):
                b = min(b, self._steps[next_step])
        if b - a > MAX_WINDOW:
            lead = min((MAX_WINDOW - (hi - lo)) // 2, 46)
            a = max(a, min(lo - lead, b - MAX_WINDOW))
            b = min(b, a + MAX_WINDOW)
            # Avoid clipping incidental decimal numbers at the edges.
            while (0 < a < lo and self._text[a - 1] in "0123456789.．"
                   and self._text[a] in "0123456789.．"):
                a += 1
            while b > hi and b < len(self._text) and self._text[b] in "0123456789.．" and self._text[b-1] in "0123456789.．":
                b -= 1
        while a < lo and self._text[a].isspace():
            a += 1
        while b > hi and self._text[b-1].isspace():
            b -= 1
        return a, b

    def _protect(self, a, b, cue):
        """Keep the surrounding clause, including negation across timestamp cuts."""
        text = self._text
        # Prefer a real clause edge over an arbitrary offset in a long block.
        if not (cue.kind in ("step", "possible_step") and a == cue.lo):
            k = bisect.bisect_left(self._clauses, a)
            if k < len(self._clauses) and a <= self._clauses[k] <= cue.lo - 12:
                if a > 0 and a not in self._joins and a not in self._hard:
                    a = self._clauses[k]
        start = max(0, a-18, self._cuts[bisect.bisect_right(self._cuts, a)-1] if self._cuts and self._cuts[0] <= a else 0)
        # A match may begin before a cut and end after it. Move to the start
        # of the modifier, or reject it if silence separates it from the cue.
        prior = text[start:min(len(text), a+6)]
        for match in _QUALIFIER.finditer(prior):
            if match.start() < a-start and (a-start <= match.end() or (not prior[match.end():a-start].strip() and a-start-match.end() <= 3)):
                a = min(a, start + match.start())
                break
        while a > 0 and a < len(text) and a not in self._hard and text[a-1] in "0123456789.．" and text[a] in "0123456789.．":
            a -= 1
        # Extend across an unfinished clause only if there is room. Do not
        # pull unrelated sentences across a pause or the next numbered step.
        if b in self._joins and b not in self._hard and cue.kind not in ("step","possible_step"):
            k = bisect.bisect_right(self._clauses,b)
            if k < len(self._clauses) and self._clauses[k] <= a + MAX_WINDOW:
                b = self._clauses[k]
        b = min(b, a + MAX_WINDOW)
        if b < cue.hi or a > cue.lo:
            return None
        if b < len(text) and b not in self._hard and b-a > 80:
            k = bisect.bisect_right(self._clauses,b)
            if k and max(cue.hi+7,b-39) <= self._clauses[k-1] <= b:
                b = self._clauses[k-1]
        # A decimal split across blocks must not become two independent numbers.
        while b < len(text) and b > a and b not in self._hard and text[b] in "0123456789.．" and text[b-1] in "0123456789.．":
            b += 1
        if b-a > MAX_WINDOW or bisect.bisect_right(self._cuts, a) < bisect.bisect_left(self._cuts, b):
            return None
        if a and text[a-1] in "不没别未非无" and a not in self._hard:
            return None
        return a, b

    def _candidates(self):
        pool = defaultdict(list)
        for cue in self._cues:
            if cue.hi - cue.lo > MAX_WINDOW:
                continue
            step = cue.kind in ("step", "possible_step")
            left, right = self._window(cue.lo, cue.hi, cue.kind)
            if cue.kind == "quantity":
                # Preserve the setup of a short comparison in the same block.
                k = bisect.bisect_right(self._starts, cue.lo) - 1
                a = self._starts[k]
                b = a + len(self._rows[k][1])
                if (cue.hi <= b and b-a <= MAX_WINDOW and not _NOISE.search(self._text, a, b)
                        and _QUANTITY.search(self._text, a, left)):
                    left = a
            protected = self._protect(left, right, cue)
            if protected is None:
                continue
            left, right = protected
            words = self._text[left:right]
            if (_NOISE.search(words) or _HOLLOW.fullmatch(words) or
                    re.search(r"(?:如果|只要|一旦|除非|就|然后|否则|而非|而不是|但是|不等于|所以|因为|例如|自动|立即)[。，！？…\s]*$", words)):
                continue
            if step:
                previous = self._stops[bisect.bisect_right(self._stops, left) - 1]
                if _NOISE.search(self._text, max(previous, left - MAX_WINDOW), left):
                    continue
            # Do not return a bare heading, a dangling comparison or a lone number.
            tail = self._text[cue.hi:right]
            head = self._text[left:cue.lo]
            if step and (sum(c.isalnum() for c in tail) < 4 or _HOLLOW.fullmatch(tail)):
                continue
            if cue.kind in ("distinction", "sequence") and sum(c.isalnum() for c in tail) < 3:
                continue
            if cue.kind == "distinction" and sum(c.isalnum() for c in head) < 2:
                continue
            if cue.kind == "condition" and re.search(r"(?:就|则|才|需要|自动|立即|必须|不要|不能|可以)$",
                                                      self._text[cue.lo:cue.hi]) and not re.search(r"\w{2}", tail):
                continue
            if cue.kind in ("case", "comparison", "reason", "procedure") and sum(c.isalnum() for c in tail) < 8:
                continue
            if cue.kind == "quantity" and sum(c.isalpha() for c in head+tail) < 5:
                continue
            if not step and sum(c.isalnum() for c in words) < 9:
                continue
            if cue.kind == "quantity" and cue.score == 9 and _BASIS.search(words):
                cue = cue._replace(score=cue.score + 2)
            pool[left, right].append(cue)
        return pool

    def select(self, limit=3):
        """Return ranked original evidence only. Absence of a cue is not a factual claim."""
        pool = self._candidates()
        chosen, seen = [], set()
        for _ in range(_limit(limit)):
            if not pool:
                break

            def rank(span):
                cues = pool[span]
                kinds = {c.kind for c in cues}
                bonus = int(bool(kinds - seen))
                if kinds & {"step", "possible_step"}:
                    bonus += 3
                if "sequence" in kinds and not seen:
                    bonus += 2
                if "comparison" in kinds and "quantity" in kinds:
                    bonus += 2
                if chosen and seen & {"sequence","step","possible_step","procedure"}:
                    prev = chosen[0]["parts"][-1]
                    edge = self._starts[prev["block"]] + prev["hi"]
                    if kinds & {"sequence","step","possible_step","procedure"} and 0 <= span[0]-edge <= 200:
                        bonus += 4
                return (max(c.score for c in cues) + bonus, len(kinds), -span[0])

            span = max(pool, key=rank)
            cues = pool.pop(span)
            a, b = span
            kinds = sorted({c.kind for c in cues})
            seen.update(kinds)
            review = []
            if "possible_step" in kinds:
                review.append("verify_step")
            if _QUANTITY.search(self._text, a, b):
                review.append(_MEASURE_REVIEW)
            chosen.append(dict(signals=kinds, review=review, parts=self._parts(a, b)))
            for x, y in list(pool):
                overlap = min(b, y) - max(a, x)
                if overlap * 5 >= 3 * min(y - x, b - a):
                    del pool[x, y]
        return dict(state="evidence" if chosen else "insufficient", items=chosen)


    def find(self, query, limit=5):
        """Compact literal search over *all* speech, independent of recommendation."""
        _limit(limit)
        terms = [query] if isinstance(query, str) else query
        _require(isinstance(terms, list) and 1 <= len(terms) <= 6)
        _require(all(isinstance(s, str) and 1 <= len(s) <= MAX_WINDOW for s in terms))
        keys = list(dict.fromkeys(_fold(s) for s in terms))
        _require(all(keys))
        hits = []
        for a, b in self._regions:
            chars, positions = [], []
            for i in range(a, b):
                compact = _fold(self._text[i])
                if compact:
                    chars.append(compact)
                    positions.extend([i] * len(compact))
            text = "".join(chars)
            events = []
            for n, key in enumerate(keys):
                off = 0
                while True:
                    k = text.find(key, off)
                    if k == -1:
                        break
                    end = k + len(key)
                    off = k + 1
                    if key[0].isdecimal() and (k > 0 and text[k-1].isdecimal() or
                            k > 1 and text[k-1] == "." and text[k-2].isdecimal()):
                        continue
                    if key[-1].isdecimal() and (end < len(text) and text[end].isdecimal() or
                            end + 1 < len(text) and text[end] == "." and text[end+1].isdecimal()):
                        continue
                    events.append((positions[k], positions[end-1] + 1, n))

            # Match all terms in a local span, in either order. A hit is never a recommendation.
            recent = {}
            for lo, hi, n in sorted(events):
                recent[n] = (lo, hi)
                if len(recent) < len(keys):
                    continue
                left = min(x for x, y in recent.values())
                right = max(y for x, y in recent.values())
                if right - left > MAX_WINDOW:
                    continue
                x, y = self._window(left, right)
                hits.append(dict(parts=self._parts(x, y),
                                 matches=[self._parts(*recent[i]) for i in range(len(keys))]))
                if len(hits) == limit:
                    return hits
                recent.clear()
        return hits


def _markdown(value):
    return re.sub(r"([\\\x60*_\[\]!<>|#^~$=])", r"\\\1", value)


def _review(data):
    """Tie review references to the source, record, current text and timing."""
    scope, source = data.get("scope"), data.get("source")
    _require(isinstance(scope, str) and scope.strip() and len(scope) <= 512)
    _require(isinstance(source, dict))
    title, url = source.get("title"), source.get("url")
    _require(isinstance(title, str) and title.strip() and len(title) <= 500)
    _require(isinstance(url, str) and 0 < len(url) <= 2048 and url.startswith("https://"))
    _require(not re.search(r'[\s<>"\\\x00-\x1f\x7f]', url))
    link = urlsplit(url)
    _require(link.hostname and link.username is None and link.password is None)
    scope_key = hashlib.sha256(_json(["review-v1", scope, title, url]).encode()).hexdigest()
    src = Transcript(data.get("speech"), scope=scope_key, ms=data.get("ms"))
    if data["action"] == "preview":
        result = src.select(3)
        shown = result["items"]
        return dict(state=result["state"], visible=shown[:2], folded=shown[2:],
                    hits=src.find(data["query"]) if "query" in data else [])
    refs = data.get("parts")
    _require(isinstance(refs, list) and 1 <= len(refs) <= MAX_WINDOW)
    # Resolve against the supplied current source, never quote caller-provided text.
    parts = [src.resolve(p) for p in refs]
    for a, b in zip(parts, parts[1:]):
        _require(a["block"] + 1 == b["block"] and a["hi"] == len(a["words"]) and
                 b["lo"] == 0 and b["start"] - a["start"] <= MAX_GAP)
    text = "".join(p["quote"] for p in parts)
    _require(text.strip() and len(text) <= MAX_WINDOW)
    # An optional subrange is relative to the resolved passage, in code points.
    bounds = data.get("selection", [0, len(text)])
    _require(isinstance(bounds, list) and len(bounds) == 2 and all(type(v) is int for v in bounds))
    start, end = bounds
    _require(0 <= start < end <= len(text) and text[start:end].strip())
    offset = start
    for part in parts:
        if offset < len(part["quote"]):
            break
        offset -= len(part["quote"])
    seconds = part["start"]
    minute, second = divmod(seconds, 60)
    stamp = f"{minute:02}:{second:02}"
    quote = "\n".join("> " + _markdown(line) for line in text[start:end].splitlines())
    name = _markdown(" ".join(title.splitlines()))
    md = f"{quote}\n\n— [{name}](<{url}>) · {stamp} (transcript block)"
    return dict(markdown=md, block=part["block"], start=seconds, words=part["words"],
                utf16=[_utf16(part["words"][:part["lo"] + offset]),
                       _utf16(part["quote"][offset:offset + end - start])])


def request(data):
    """One request; no file arguments, background tasks, or external services."""
    _require(isinstance(data, dict))
    if data.get("action") in ("preview", "quote"):
        return _review(data)
    src = Transcript(data.get("speech"), scope=data.get("scope", ""), ms=data.get("ms"))
    action = data.get("action", "select")
    if action == "select":
        return src.select(data.get("limit", 3))
    if action == "find":
        return {"hits": src.find(data.get("query"), data.get("limit", 5))}
    if action == "resolve":
        return src.resolve(data.get("part"))
    raise ValueError("unsupported action")


def main():
    try:
        raw = sys.stdin.buffer.read(2_000_001)
        _require(len(raw) <= 2_000_000)
        answer = request(json.loads(raw.decode("utf-8")))
        sys.stdout.buffer.write((_json(answer) + "\n").encode("utf-8"))
    except (TypeError, ValueError, OverflowError, RecursionError):
        sys.stderr.write("Invalid input or stale reference.\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
