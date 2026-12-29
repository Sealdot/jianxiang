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


# Speech-to-text block boundaries describe time. An explanation, a result
# or the second side of a comparison can arrive in a different block.
_LINKS = {
    "setup": r"第一步|第一件事|最开始|首先|准备好|第一点|前提|先得|需要先|先要|先把|先将|第一件事情|先来|一上来|第一种",
    "action": r"打开|点击|选择|输入|复制|粘贴|安装|拖入|导入|上传|下载|勾选|设置|保存|按住|调整|找到|添加|切换|生成",
    "next": r"然后|接下来|再把|再将|接着|第二步|第三步|下一步|最后一步|第二种",
    "compare": r"相比|比起|比较起来|对比|同样|相同|原来是|以前是|现在是|不同|差别|差距|区别|前者|后者|一方面|另一方面|要比|更适合|一个是|另一个|另外一个|分别|两种|两款|反过来|比之前|比原来|各自|而另|比以前|比上|第二个|另一个是",
    "example": r"举个|比如|举例|举一个|就拿|当时|前几天|之前|上次|后来我|之前我|我之前|我最近|我上次|我自己|我曾经|我发现|我用|我做|我试过|我买|我花|我当|我有个|以前我|我平时|前段时间|这两天|前两天|有一次|那时候|我试|我以前|上个月|第一次|一开始",
    "result": r"最后|结果|后来|之后|解决了|我发现|没想到|最终|变成|这样就|到现在|现在已经|事实证明|完成后|从而|这就|省了|实现了|提高了|减少了|后面|发现|开始用|好处是|所以就|就这样|实际|过后|到最后|会得到|就能|就可以",
    "view": r"我认为|我觉得|我相信|我建议|我更|我推荐|我个人|我想|其实是|我坚持|我觉得应该|我不建议|我的建议|我的观点|我的看法|我想说|我会选择|我希望|我的想法|我的经验|我更喜欢|我一直觉得|在我看来|我的理解|核心是|关键是|最重要|建议大家",
    "why": r"因为|原因|理由|之所以|所以|为什么|在于|意味着|毕竟|取决于|问题是|问题在|本质上|好处|缺点|优点|优势",
    "limit": r"需要先|记得|一定不能|不要|前提|除非|只有|如果|只要|一定要|不一定|但是|不过|反而|并不|并非|而不是|不代表|不等于|不适合|需要注意|千万|否则|必须|不能",
}
_LINKS = {key: re.compile(value) for key, value in _LINKS.items()}
_TURN = re.compile(r"第一步|第二步|第三步|第一个|第二个|首先|接下来|然后|如果|最后|一开始|当时|后来|结果|举个|比如|所以|但是|而且|因为|为什么|我认为|我觉得|我建议|我发现|现在|那么|也就是说|我们先|咱们先|只要|另外|一个是|另一个|相比|对比|实际上")
_VISUAL = re.compile(r"如图|这个位置|看[下看]?这里|看[下一]*这个|给你们看|看这个地方|这个按钮|看一下图|大家看|给你看|看一下画面|展示一下|看屏幕|屏幕上|画面中|给大家看|这张图|这个图|看一下效果|这里点击|看一下这个|看一下这里")
_UNCERTAIN = re.compile(r"好像叫|记不清|我忘了|叫什么|不太确定|不知道叫|没听清|名字忘了|忘记叫什么|这个型号|这款型号|好像是")
_WEAK_END = re.compile(r"(?:如果|只要|一旦|除非|就|然后|否则|而非|而不是|但是|不等于|所以|因为|例如|自动|立即|它的|这个|那个|分别是|打开|点击|选择|第一步|第二步|最后一步)[。，！？…\s]*$")
_WORDS = re.compile(r"[a-z]{2,}|[一-龥]+", re.I)
_FILLER = set("这个 那个 这里 这样 其实 一个 现在 因为 就是 我们 你们 他的 它的 然后 所以 有一 大家 可以 没有 一下 怎么 什么 这种 但是 还是 也是 真的 视频 朋友 时候 一些 知道 这是 他们 如果 里面 那么 自己 进行 非常".split())


_ITEM = re.compile(r"第[一二三四五六七八九十0-9]+[种个件台款张组]|(?:这|那|另一|一)[种个件台款张组]|接着看|再看|换成")
_GENERIC_MEASURES = set("分别 尺寸 用时 花费 总共 总计 长度 宽度 高度 平均 价格 时间 直径 大概 左右 大约 需要 只有 两个 一个 第一 第二 第三 第一款 是在 还是 它是 对于 那个 一共 应该 目前 约为 到了 这个".split())
_PROMPT_WORDS = set("如何 怎样 具体 什么 哪些 这个 哪个 哪种 为什么 作者 口播 如何 怎么 提到 说了 做了 这段 以及 是否 需要 依据 描述 什么的".split())


# Distinguish an actual change from a promise ("就可以"), and an exception
# from a generic transition ("但是"). These are retrieval cues only.
_CHAIN = {
    "scene": r"原先|原本|当初|我曾|上次|之前|当时|最早|过去|有一次|那次|有一位|有个|一开始|起初|开始时|举个|比如|就拿|本来|头一回|最初|本身是|碰到|遇到|难题|苦恼|尝试|试了|实测",
    "method": r"通过|用了|用的是|我用|换成|改成|换了|采用|尝试|试着|试了|试过|做了|操作|做法|办法|方式|利用|于是|后来|我们把|我把|决定|我先|实际做|处理|交给|拆成|先将|先把|再把|让它|让他|改用|改为|去做|开始用|开始做|重新|调整|替换|改造|测试了|接入|我就|我们就",
    "outcome": r"结果|最后发现|后来发现|才发现|最终|没想到|现在已经|自从|变成|证明|做完|完成了|效果|带来|解决了|发现了|节约|节省|省了|降低|提高|提升|增加|减少|下降|多了|少了|再也|再没|成功|失败|终于|导致|实现了|变得|变为|做到了|只用了|只剩|只花|赚了|亏了|上升|翻了|增长|搞定|做出来|拿到了|跑通|得到了|出来了|有效|结局|从.{1,12}到[约近了\d一二三四五六七八九十]",
    "claim": r"我认为|我觉得|我建议|我的建议|我不建议|我更|我个人|我选择|我选|我主张|我反对|我推荐|我坚持|我看[来法]|观点|我的理解|我的想法|我的看法|个人建议|在我看来|建议大家|结论|我想说|关键[是的]|最重要|核心[是在]|我的经验|我倾向|我想告诉|我相信|我不推荐|我宁愿|我不赞成|我不认同|我支持|我还是|我喜欢|最好是|我通常|我一般",
    "basis": r"因为|原因|理由|之所以|为什么|有几个好处|好处是|优势|缺点|坏处|问题在|问题是|就在于|是由于|导致|意味着|本质|毕竟|根本在|价值在|相比之下|重要的是|基于|考虑到|决定了|所以我|这也是|而且会|在于|目的就是",
    "bound": r"只有|仅限|除非|前提|不适合|并非|并不|不建议|有条件|要看|得看|注意|只在|未必|不能|不一定|取决于|不代表|不等于|不意味着|局限|例外|限制|反例|需要注意|别以为|否则|而不是|但是如果|但如果|如果.{1,26}(?:就|才|那么|的话)|至少要|必须|仅仅是|只适合|只适用于|不适用|也得|不包括|不保证|不能够|无法|还没|要是|尚未|仅凭|并没有|只能|未验证|没试过|不应该",
}
_CHAIN = {name: re.compile(expr) for name, expr in _CHAIN.items()}
_BACKGROUND = _GENERIC_MEASURES | _FILLER | set("时候 这样 然后 还有 就能 其实 是我 发现 看到 知道 觉得 可能 就会 已经 非常 的话 今天 现在 怎么 你看 一种 就在 比如 为什么 下来 开始 之前 我们 朋友 一样 所以 对于 觉得 而且 一直 时间 那个".split())
_GAP = " … "
_SAMPLE = re.compile(r"[a-zA-Z][a-zA-Z ,’‘'\-\.\?\!]{35,}")
_STORIES = (("scene", "method", "outcome"), ("claim", "basis", "bound"))
_TRANSITIONS = re.compile(r"接下来讲|另一个话题|再讲一个|换个话题|第二个案例|另外一个例子|再看一个例子|另一个问题|话题回到")


def _roles(text):
    roles = set()
    for key, regex in _CHAIN.items():
        hit = regex.search(text)
        if hit and hit.end() + 5 <= len(text):
            roles.add(key)
    return roles


def _terms(text):
    """Literal fragments only, with repeated background phrases discounted."""
    for run in _WORDS.findall(text.lower()):
        if run.isascii():
            yield run
        else:
            for i in range(len(run)-1):
                term = run[i:i+2]
                if term not in _FILLER:
                    yield term


def _structure(text):
    counts = {k: len(rex.findall(text)) for k, rex in _LINKS.items()}
    kinds = {k for k, count in counts.items() if count}
    # Score relationships, not just standalone signal frequency.
    groups = {
        "procedure": min(counts["action"], 3) * 2 + 5 * ("setup" in kinds) + 3 * ("next" in kinds),
        "case": 5 * ("example" in kinds) + 4 * ("result" in kinds),
        "comparison": min(2, counts["compare"]) * 5 + 3 * ("limit" in kinds),
        "reason": 6 * ("view" in kinds) + 4 * ("why" in kinds),
    }
    if "action" in kinds and kinds & {"setup", "next"}:
        groups["procedure"] += 5
    if {"example", "result"} <= kinds:
        groups["case"] += 8
    if "compare" in kinds and (kinds & {"limit", "result"} or _BASIS.search(text)):
        groups["comparison"] += 5
    if "view" in kinds and kinds & {"why", "limit"}:
        groups["reason"] += 7
    return groups, kinds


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

    def _subject_pair(self, leader):
        """Separate two recurring labels from a preceding, unrelated measurement."""
        text = self._text
        left, right = leader
        # Only reconsider a passage that already mixes two measurements.
        numbers = list(_QUANTITY.finditer(text, left, min(len(text), right + MAX_WINDOW)))
        if len(numbers) < 3 or numbers[1].end() > right:
            return None
        old, first, second = numbers[:3]
        if not 25 <= second.start() - first.start() <= MAX_WINDOW:
            return None
        units = {_fold(re.sub(_NUM, "", m.group())) for m in (first, second)}
        if len(units) > 1 and not any(units <= group for group in (
                {"毫米", "厘米", "米", "千米", "公里"}, {"毫秒", "秒", "分钟", "小时"},
                {"克", "千克", "公斤", "毫克"}, {"毫升", "升"}, {"元", "万元", "亿元"})):
            return None

        def labels(start, end):
            return set(_terms(text[max(start, end-18):end])) - _GENERIC_MEASURES

        def heading(start, pos):
            markers = list(_ITEM.finditer(text, max(start, pos-16), pos))
            return markers[-1].start() if markers else pos

        common = labels(old.end(), first.start()) & labels(first.end(), second.start())
        common -= labels(0, old.start())
        if not common:
            return None
        # An ASR pause can separate the two passages. It must never occur
        # within a quotation, even when the same label appears on both sides.
        lo, hi = self._regions[bisect.bisect_right(self._cuts, first.start())]
        lo2, hi2 = self._regions[bisect.bisect_right(self._cuts, second.start())]
        if second.end() > hi2 or (lo != lo2 and hi != lo2):
            return None
        for word in sorted(common, key=lambda w: (-len(w), w)):
            x = text.rfind(word, old.end(), first.start())
            y = text.rfind(word, max(lo2, first.end()), second.start())
            if x < 0 or y < 0:
                continue
            a = heading(old.end(), x)
            b = heading(max(first.end(), lo2), y)
            if b - lo2 < 16:
                b = lo2
            end = min(hi, b)
            i = bisect.bisect_left(self._clauses, second.end()+12)
            c = min(hi2, b + MAX_WINDOW, self._clauses[i] if i < len(self._clauses) else hi2)
            if not (24 <= end-a <= MAX_WINDOW and first.end() <= end
                    and second.end() <= c and c-b >= 24):
                continue
            pair = ((a, end), (b, c))
            if any(lo_ < pos < hi_ and self._unsafe_edge(pos, lo_, hi_)
                   for span, (lo_, hi_) in zip(pair, [(lo, hi), (lo2, hi2)]) for pos in span):
                continue
            if any(_NOISE.search(text, u, v) or _WEAK_END.search(text[u:v])
                   or len(_QUANTITY.findall(text, u, v)) != 1 for u, v in pair):
                continue
            return pair
        return None

    def _context_spans(self):
        """Candidate intervals split on meaning before timestamps, never across a long pause."""
        text = self._text
        seen = set()
        for lo, hi in self._regions:
            # Avoid bridging promotional language or dropping a negation.
            edges = {lo, hi}
            for regex, at_end in ((_CLAUSE, True), (_TURN, False)):
                edges.update(m.end() if at_end else m.start() for m in regex.finditer(text, lo, hi))
            edges_set = edges
            edges = sorted(edges)
            anchors = set(edges)
            anchors.update(self._starts[bisect.bisect_left(self._starts, lo):bisect.bisect_left(self._starts, hi)])
            # Some ASR sources have no punctuation at all.
            anchors.update(range(lo, hi, 56))
            # At most two excerpts fit on the first screen. Preserve a short
            # source in full if it can be split safely into two such excerpts.
            if MAX_WINDOW < hi-lo <= 2 * MAX_WINDOW:
                anchors.add(lo + MAX_WINDOW)
                anchors.add(hi - MAX_WINDOW)
            for m in _NOISE.finditer(text, lo, hi):
                anchors.add(m.start())
            # Keep dense ASR punctuation from spawning a candidate per character.
            last_anchor = lo - 6
            for edge in sorted(anchors):
                if edge-last_anchor < 5 and edge != hi and edge not in self._hard:
                    continue
                last_anchor = edge
                for left in (edge, max(lo, edge - MAX_WINDOW)):
                    right = min(hi, left + MAX_WINDOW)
                    if left not in edges_set and right in edges_set:
                        i = bisect.bisect_left(edges, left)
                        if edges[i] <= left+35:
                            left = edges[i]
                    elif left in edges_set and right not in edges_set:
                        i = bisect.bisect_right(edges, right)-1
                        if edges[i] >= right-35:
                            right = edges[i]
                    if right-left < 32 or (left, right) in seen:
                        continue
                    seen.add((left, right))
                    if any(lo < e < hi and self._unsafe_edge(e, lo, hi) for e in (left, right)):
                        continue
                    segment = text[left:right]
                    if _HOLLOW.fullmatch(segment) or _NOISE.search(segment) or _WEAK_END.search(segment):
                        continue
                    quality = sum(2 if e in self._hard else int(e in edges_set) for e in (left, right))
                    yield left, right, quality

    def _unsafe_edge(self, e, lo, hi):
        text = self._text
        if text[e-1] in "不没别未非无" or (text[e-1:e+1].isascii() and text[e-1:e+1].isalnum()):
            return True
        if text[e-1] in "0123456789.．" and text[e] in "0123456789.．":
            return True
        start = max(lo, e-20)
        snippet = text[start:min(e+20, hi)]
        cut = e-start
        if any(m.start() < cut < m.end() for m in _QUANTITY.finditer(snippet)):
            return True
        return any(m.start() < cut and (cut <= m.end() or not snippet[m.end():cut].strip())
                   for m in _QUALIFIER.finditer(snippet))

    def _context_candidates(self, query=None):
        counts = Counter(_terms(self._text))
        opening = set(_terms(self._text[:125]))
        for a, b, edges in self._context_spans():
            text = self._text[a:b]
            terms = set(_terms(text))
            if query is not None and not terms & query:
                continue
            groups, kinds = _structure(text)
            signals = {key for key, value in groups.items() if value >= 8}
            if _CONDITION.search(text):
                signals.add("condition")
            if _CONTRAST.search(text):
                signals.add("distinction")
            if _SEQUENCE.search(text):
                signals.add("sequence")
            measured = _QUANTITY.findall(text)
            if measured:
                signals.add("quantity")
            if _VISUAL.search(text):
                signals.add("visual_context")
            if _UNCERTAIN.search(text):
                signals.add("uncertain_name")
            pos = bisect.bisect_left(self._steps, a)
            if pos < len(self._steps) and self._steps[pos] < b:
                signals.add("step")
            if not signals:
                if query is None and ((not kinds and not _roles(text)) or len(text) < 50):
                    continue
                signals.add("context")
            repeated = {k for k in terms if counts[k] >= 2}
            theme = min(8, len(repeated)/3 + len(repeated & opening)/2)
            rank = max(groups.values()) + min(6, len(kinds)) + edges + theme
            rank += 4 * ("condition" in signals) + 2 * ("distinction" in signals)
            rank += 5 * ("sequence" in signals) + min(4, len(measured)*2)
            rank += 4 * (len(measured) > 1 and bool(_BASIS.search(text)))
            # A single "look here" may just be an introduction. Preserve
            # the verbal context around actual demonstrations.
            if "visual_context" in signals:
                # Leave space *after* the visual pointer for what was actually said.
                pointer = _VISUAL.search(text)
                rank += 6 if pointer.end() <= len(text)//2 else 0
            rank += 4 * (len(_VISUAL.findall(text)) > 1)
            if "step" in signals:
                rank += 6 + 3 * (len(_STEP.findall(text)) > 1)
            rank += 2 * (a == 0 or b == len(self._text)) + min(3, len(text)/45)
            if b >= len(self._text)-110 and kinds & {"result", "why", "view", "limit"}:
                rank += 3
            if len(self._text) <= MAX_WINDOW*2:
                rank += 6 * (a == 0 or b == len(self._text))
            if query is None:
                yield (a, b), (rank, signals, repeated)
            else:
                # Match only the user's words. Rare matches carry more
                # weight than repeated background words.
                hits = terms & query
                rank += sum(12 + 18 / counts.get(term, 1) for term in sorted(hits))
                yield (a, b), (rank, signals, hits)

    def _narrative_pair(self, spans):
        """Jointly rank two distinct passages. Bound the search even on long input."""
        if len(spans) < 2 or len(self._text) <= 2 * MAX_WINDOW or self._steps:
            return None
        leader = max(spans, key=lambda s: spans[s][0])
        if any("comparison" in tags and "quantity" in tags and score >= spans[leader][0]-8
               for score, tags, _ in spans.values()):
            return None
        opening = set(_terms(self._text[:100])) - _GENERIC_MEASURES
        roles, weight, by_role = {}, {}, defaultdict(list)
        for s, (score, _, terms) in spans.items():
            a, b = s
            evidence = self._text[a:b]
            tags = _roles(evidence)
            if not tags:
                continue
            roles[s] = tags
            weight[s] = (score * 0.4 + min(6, len(terms & opening)) +
                         2 * (a == 0) + 2 * (b == len(self._text)) + (b-a) / 50)
            for tag in tags:
                by_role[tag].append(s)
        turns = [m.start() for m in _TRANSITIONS.finditer(self._text)]
        best, pair = -1, None
        for chain in _STORIES:
            required = set(chain)
            core = required - {"scene", "bound"}
            if not core <= by_role.keys():
                continue
            # Keep distinct neighborhoods for each role. Sliding the same
            # window a few characters must not crowd out a distant outcome.
            keep = set()
            for tag in chain:
                bins = set()
                for s in sorted(by_role[tag], key=lambda s: (-weight[s], s)):
                    if s[0] // 48 in bins:
                        continue
                    keep.add(s)
                    bins.add(s[0] // 48)
                    if len(bins) >= 12:
                        break
            choices = sorted(keep)
            for i, left in enumerate(choices):
                a, b = left
                for right in choices[i+1:]:
                    c, d = right
                    if b > c or self._text[a:b] == self._text[c:d]:
                        continue
                    covered = (roles[left] | roles[right]) & required
                    if not core <= covered:
                        continue
                    # Preserve both sides of a relationship. A repeated opening
                    # is a poor substitute for an omitted cause or exception.
                    first = roles[left] & covered
                    last = roles[right] & covered
                    if not ((first - last) or (last - first)):
                        continue
                    common = (spans[left][2] & spans[right][2]) - _GENERIC_MEASURES
                    if chain == _STORIES[0] and "method" not in first and "outcome" not in last:
                        continue
                    if c-b > 300 and not common:
                        continue
                    if bisect.bisect_left(turns, b) < bisect.bisect_right(turns, c):
                        continue
                    if len(covered) == 2 and not common and c-b > 65:
                        continue
                    joint = weight[left] + weight[right] + min(6, len(common))
                    joint += 14 * (len(covered) == 3) + 4 * bool(first-last and last-first)
                    joint += 4 * (chain[0] in first and chain[-1] in last)
                    joint += 6 * ("method" in first and "outcome" in last)
                    joint += 3 * ("basis" in first and "bound" in last)
                    joint += 3 * (c-b <= 50) - min(6, (c-b)/110)
                    if joint > best:
                        best, pair = joint, (left, right)
        return pair

    def _contexts(self, limit, query=None):
        spans = dict(self._context_candidates(query))
        result, used = [], set()
        previous = None
        story = self._narrative_pair(spans) if query is None else None
        while spans and len(result) < max(2, limit):
            def priority(span):
                score, signals, terms = spans[span]
                if previous:
                    gap = max(previous[0] - span[1], span[0] - previous[1])
                    shared = signals & result[0]["signals"]
                    if query is None:
                        score += min(4, len(terms & used))
                    else:
                        score += 18 * len(terms - used)
                    if gap < 45 and shared & {"step", "sequence", "procedure", "case"}:
                        score += 5
                    if gap > MAX_WINDOW and not shared:
                        score += 2
                    if shared & {"comparison", "visual_context"}:
                        score += 3
                    if shared & {"comparison", "procedure"} and gap < 45:
                        score += 3
                return score, -span[0]
            a, b = max(spans, key=priority)
            if query is None and len(result) < 2:
                pair = self._subject_pair((a, b))
                if not pair and story:
                    a, b = story[len(result)]
                if pair:
                    # Replace both slots together. Never leave a comparison
                    # half assembled next to a passage on a different topic.
                    result = [dict(start=u, signals={"comparison", "quantity"},
                                   review=self._warnings(u, v), parts=self._parts(u, v))
                              for u, v in pair]
                    previous = pair[0]
                    used = set(_terms(self._text[pair[0][0]:pair[0][1]]))
                    spans = {s: value for s, value in spans.items()
                             if all(s[1] <= u or s[0] >= v for u, v in pair)}
                    continue
            _, signals, terms = spans[a, b]
            if not result:
                previous = (a, b)
            used.update(terms)
            review = self._warnings(a, b)
            if signals == {"context"}:
                review.append("check_context")
            result.append(dict(start=a, signals=signals, review=review, parts=self._parts(a, b)))
            chosen_text = self._text[a:b]
            spans = {s: value for s, value in spans.items()
                     if (s[1] <= a or s[0] >= b) and self._text[s[0]:s[1]] != chosen_text}
        # Render two related sections in source order. The third remains folded.
        if len(result) > 1 and result[1]["start"] < result[0]["start"]:
            result[0], result[1] = result[1], result[0]
        for z in result:
            z.pop("start")
            z["signals"] = sorted(z["signals"])
        return result[:limit]

    def _warnings(self, a, b):
        notes = []
        if _QUANTITY.search(self._text,a,b) or _UNCERTAIN.search(self._text,a,b):
            notes.append(_MEASURE_REVIEW)
        if _VISUAL.search(self._text,a,b):
            notes.append("check_visual")
        if any(m.group(2) == "部" and m.start() in self._steps for m in _STEP.finditer(self._text, a, b)):
            notes.append("verify_step")
        return notes

    def _compact(self):
        """Keep the entire explanation when it fits in one or two safe passages."""
        text = self._text
        n = len(text)
        if n > 2 * MAX_WINDOW or len(self._regions) != 1:
            return []
        if (n < 44 and not (n >= 20 and (_VISUAL.search(text) or _UNCERTAIN.search(text)))
                and not (_LINKS["view"].search(text) and _LINKS["why"].search(text))):
            return []
        if _NOISE.search(text) or _HOLLOW.fullmatch(text) or _WEAK_END.search(text):
            return []
        if self._steps or sum(c.isalpha() for c in text) < 8:
            return []
        cuts = [0, n]
        if n > MAX_WINDOW:
            turns = {m.start() for m in _TURN.finditer(text)}
            def quality(i):
                boundary = 4 if i in self._hard else 3 if i in self._clauses else 2 if i in turns else 0
                return boundary, -abs(2*i - n)
            choices = [i for i in range(max(24, n-MAX_WINDOW), min(n-24, MAX_WINDOW)+1)
                       if not self._unsafe_edge(i, 0, n) and not _WEAK_END.search(text[:i])]
            if not choices:
                return []
            cuts.insert(1, max(choices, key=quality))
        items = []
        for a, b in zip(cuts, cuts[1:]):
            signals = {cue.kind for cue in self._cues if a <= cue.lo and cue.hi <= b}
            notes = self._warnings(a, b)
            if not signals or n < 110:
                notes.append("check_context")
            items.append(dict(signals=sorted(signals or {"context"}), review=notes, parts=self._parts(a, b)))
        return items

    def select(self, limit=3):
        """Return ranked original evidence only. Absence of a cue is not a factual claim."""
        _limit(limit)
        compact = self._compact()
        if compact:
            return dict(state="evidence", items=compact[:limit])
        if len(self._text) >= 110 and (not self._steps or len(self._rows) > 1):
            contexts = self._contexts(limit)
            if contexts:
                return dict(state="evidence", items=contexts)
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
            review = self._warnings(a, b)
            chosen.append(dict(signals=kinds, review=review, parts=self._parts(a, b)))
            for x, y in list(pool):
                overlap = min(b, y) - max(a, x)
                if overlap * 5 >= 3 * min(y - x, b - a):
                    del pool[x, y]
        return dict(state="evidence" if chosen else "insufficient", items=chosen)


    def _alternating(self):
        """Keep the descriptions surrounding repeated, long foreign-language samples."""
        text = self._text
        if len(text) < 2*MAX_WINDOW:
            return []
        runs = []
        for a, b in self._regions:
            start = a
            for example in _SAMPLE.finditer(text, a, b):
                end = example.start()
                while end > start and text[end-1].isspace():
                    end -= 1
                if 28 <= end-start <= MAX_WINDOW and not _NOISE.search(text, start, end):
                    runs.append((start, end))
                else:
                    runs.clear()
                start = example.end()
                if len(runs) == 3:
                    break
            if len(runs) == 3:
                break
            runs.clear()
        if len(runs) < 3:
            return []
        subjects = [set(_terms(text[a:b])) - _BACKGROUND for a, b in runs]
        if min(len(subjects[0] & s) for s in subjects[1:]) < 2:
            return []
        # Only trim the last preamble at a clause or claim boundary.
        # Do not skip the middle subject to fit a more distant recommendation.
        (a, b), (c, d), (e, f) = runs
        if not all(sum("\u3400" <= ch <= "\u9fff" for ch in text[i:j]) >= 16 for i, j in runs):
            return []
        if any(_WEAK_END.search(text[i:j]) for i, j in runs):
            return []
        room = MAX_WINDOW - (d-c) - len(_GAP)
        starts = {e, *(m.start() for m in _CHAIN["claim"].finditer(text, e, f)),
                  *(m.end() for m in _CLAUSE.finditer(text, e, f))}
        for k in sorted(starts):
            if (28 <= f-k <= room and not self._unsafe_edge(k, e, f)
                    and not _QUALIFIER.search(text, e, k) and not _QUANTITY.search(text, e, k)):
                return [[(a, b)], [(c, d), (k, f)]]
        return [[(a, b)], [(c, d)], [(e, f)]]

    def _bridge(self, picks):
        """Keep a contiguous explanation if the middle would otherwise disappear."""
        n = len(self._text)
        if not (2 * MAX_WINDOW < n <= 8 * MAX_WINDOW) or self._steps or len(picks) < 2:
            return []
        first, second = picks[:2]
        if all({"comparison", "quantity"} <= set(p["signals"]) for p in (first, second)):
            return []
        if n > MAX_WINDOW * 3 and any("visual_context" in item["signals"] for item in picks[:2]):
            return []
        refs = first["parts"], second["parts"]
        selected = [(self._starts[r[0]["block"]] + r[0]["lo"],
                     self._starts[r[-1]["block"]] + r[-1]["hi"]) for r in refs]
        if selected[1][0] <= selected[0][1]:
            return []
        text = self._text
        counts = Counter(_terms(text))
        subject = set(_terms(text[:100])) - _BACKGROUND

        def value(pair):
            spans = [text[a:b] for a, b in pair]
            sets = [set(_terms(s)) - _BACKGROUND for s in spans]
            roles = set().union(*map(_roles, spans))
            shared = sets[0] & sets[1]
            key = {w for w in sets[0] | sets[1] if counts[w] > 1}
            score = min(12, len(shared)) + min(10, len(key & subject)) + min(8, len(key)/3)
            score += 3 * len(roles) + 5 * sum(set(c) <= roles for c in _STORIES)
            score += sum(len(s) for s in spans)/50
            score += sum(2 * bool(_QUANTITY.search(s)) + 2 * bool(_CONDITION.search(s)) for s in spans)
            score += 3 * bool(set(roles) & {"basis", "outcome"})
            score += 4 * (pair[0][0] < n/4)
            return score

        essential = set().union(*(_roles(text[a:b]) for a, b in selected)) & {"claim", "bound", "outcome"}
        best = value(selected)
        result = []
        for lo, hi in self._regions:
            if hi-lo < 240:
                continue
            edges = sorted({lo, hi, *(m.end() for m in _CLAUSE.finditer(text, lo, hi)),
                            *(m.start() for m in _TURN.finditer(text, lo, hi))})
            cuts = set(edges) | {lo + MAX_WINDOW, hi - MAX_WINDOW}
            for mid in sorted(cuts):
                if min(mid-lo, hi-mid) < 112 or self._unsafe_edge(mid, lo, hi):
                    continue
                a, b = max(lo, mid-MAX_WINDOW), min(hi, mid+MAX_WINDOW)
                left = edges[bisect.bisect_left(edges, a)]
                right = edges[bisect.bisect_right(edges, b)-1]
                if left-a <= 20:
                    a = left
                if b-right <= 20:
                    b = right
                if any(lo < i < hi and self._unsafe_edge(i, lo, hi) for i in (a, b)):
                    continue
                if (_NOISE.search(text, a, b) or _WEAK_END.search(text[a:mid]) or _WEAK_END.search(text[mid:b])
                        or _HOLLOW.fullmatch(text[a:mid]) or _HOLLOW.fullmatch(text[mid:b])):
                    continue
                if not essential <= (_roles(text[a:mid]) | _roles(text[mid:b])):
                    continue
                candidate = [(a, mid), (mid, b)]
                bonus = 15 if n <= 3 * MAX_WINDOW else 0
                score = value(candidate) + bonus
                if score > best:
                    best, result = score, candidate
        return result

    def _snippets(self):
        """Safe short intervals, with space reserved for a gap on the same card."""
        text = self._text
        width = (MAX_WINDOW - len(_GAP)) // 2
        for lo, hi in self._regions:
            edges = {lo, hi}
            edges.update(m.end() for m in _CLAUSE.finditer(text, lo, hi))
            edges.update(m.start() for m in _TURN.finditer(text, lo, hi))
            edges.update(lo+m.end() for m in re.finditer(r"\s+", text[lo:hi]))
            edges.update(self._starts[bisect.bisect_left(self._starts, lo):bisect.bisect_left(self._starts, hi)])
            for pattern in _CHAIN.values():
                edges.update(m.start() for m in pattern.finditer(text, lo, hi))
            cuts = sorted(p for p in edges if p in (lo, hi) or not self._unsafe_edge(p, lo, hi))
            for i, a in enumerate(cuts):
                j = bisect.bisect_right(cuts, a+width)-1
                if j <= i:
                    continue
                b = cuts[j]
                s = text[a:b]
                if (b-a < 34 or _WEAK_END.search(s) or _NOISE.search(s)
                        or _HOLLOW.fullmatch(s) or sum(c.isalpha() for c in s) < 12):
                    continue
                yield a, b, s

    def _conclusion(self, items, *, measured=False):
        """Prefer a substantive late result over two excerpts from the introduction."""
        text = self._text
        n = len(text)
        if (not 10 * MAX_WINDOW < n <= 12000 or self._steps or len(items) < 2
                or any({"comparison", "quantity"} <= set(it["signals"]) for it in items[:2])
                or any("sequence" in it["signals"] for it in items[:2])):
            return []
        opening = set(_terms(text[:130])) - _BACKGROUND
        # The last few sentences can be an unrelated call to action. Rank
        # safe candidates in the closing discussion against an earlier one.
        earlier, closing = [], []
        for (a, b), (rank, signals, terms) in self._context_candidates():
            if b-a < 95:
                continue
            words = text[a:b]
            tags = _roles(words)
            if _LINKS["result"].search(words):
                tags.add("outcome")
            if not tags:
                continue
            topics = terms - _BACKGROUND
            value = rank * .25 + 2 * len(tags) + min(4, len(topics & opening))
            if b >= n - 3 * MAX_WINDOW and tags & {"outcome", "bound", "claim", "basis", "method"}:
                value += 5 * bool(tags & {"outcome", "bound", "claim"})
                value += 4 * bool(_QUANTITY.search(words)) + 8 * (b == n)
                closing.append((value, a, b, tags, topics))
            if tags & {"method", "claim", "scene", "basis"}:
                earlier.append((value, a, b, tags, topics))
        current = set().union(*(_roles("".join(p["quote"] for p in row["parts"])) for row in items[:2]))
        best, result = 0, []
        for value, c, d, later, shared in sorted(closing, key=lambda z: -z[0])[:12]:
            for score, a, b, first, terms in earlier:
                overlap = terms & shared
                if (c < b or len(overlap) < 2 or text[a:b] == text[c:d]
                        or not (later - first) or not (first - later)):
                    continue
                if (current - first - later) & {"bound", "claim"}:
                    continue
                if measured and not ("method" in first and "outcome" in later and
                                     (_QUANTITY.search(text, a, b) or _QUANTITY.search(text, c, d))):
                    continue
                pair = value + score + min(10, 2*len(overlap)) + 3 * (a < n/3)
                pair += 5 * ("method" in first and "outcome" in later)
                pair += 5 * ("basis" in first and bool(later & {"claim", "bound"}))
                if pair > best:
                    best, result = pair, [[(a, b)], [(c, d)]]
        return result

    def _distant(self, items):
        """For multi-topic speech, anchor details to a premise and a later consequence."""
        text = self._text
        n = len(text)
        if n < 10 * MAX_WINDOW or n > 12000 or self._steps or len(items) < 2:
            return []
        if (any("visual_context" in it["signals"] or {"procedure", "sequence"} <= set(it["signals"])
                for it in items[:2]) or all({"comparison", "quantity"} <= set(it["signals"]) for it in items[:2])):
            return []
        start = next((s for s in self._context_spans() if s[0] == 0), None)
        if not start:
            return []
        words = text[:start[1]]
        terms = set(_terms(words)) - _BACKGROUND
        setup = _roles(words)
        if not setup and not _QUANTITY.search(words) and not _LINKS["compare"].search(words):
            return []
        # Retrieve an explanation and a qualification or outcome, each anchored
        # in the opening subject. Keep both pieces related and in reading order.
        pool = []
        for a, b, s in self._snippets():
            if a < start[1]:
                continue
            shared = (set(_terms(s)) - _BACKGROUND) & terms
            tags = _roles(s)
            if not tags:
                continue
            strength = (b-a)/14 + 2*len(tags) + min(8, 2*len(shared))
            strength += 3*bool(_QUANTITY.search(s)) + 2*bool(_CONDITION.search(s))
            pool.append((strength, a, b, tags, shared))
        pool.sort(key=lambda z: (-z[0], z[1]))
        best, result = 0, []
        for score, a, b, tags, common in pool[:24]:
            if not tags & {"method", "basis", "claim"}:
                continue
            for value, c, d, later, shared in pool[:32]:
                if c < b or c < n/2 or not later & {"bound", "outcome"}:
                    continue
                if not (common and shared) or text[a:b] == text[c:d] or text[a:b] in words or text[c:d] in words:
                    continue
                union = setup | tags | later
                if not any(set(chain) <= union for chain in _STORIES):
                    continue
                rank = score + value + 4 * d/n + 2 * len(shared & common)
                rank += 5 * ("basis" in tags and "bound" in later)
                rank += 5 * ("method" in tags and "outcome" in later)
                if rank > best:
                    best = rank
                    result = [[(0, start[1])], [(a, b), (c, d)]]
        return result

    def _details(self, picks):
        """Find short, independently citable passages for scattered explanations."""
        n = len(self._text)
        if not 2 * MAX_WINDOW < n <= 12000 or self._steps:
            return []
        if len(picks) >= 2 and all({"comparison", "quantity"} <= set(p["signals"]) for p in picks[:2]):
            return []
        text = self._text
        topics = Counter(_terms(text))
        opening = set(_terms(text[:112])) - _BACKGROUND
        candidates = {}
        for a, b, s in self._snippets():
            tags = _roles(s)
            if _QUANTITY.search(s):
                tags.add("quantity")
            if _LINKS["compare"].search(s):
                tags.add("compare")
            if _LINKS["action"].search(s):
                tags.add("action")
            if _SEQUENCE.search(s) or _ORDER.search(s):
                tags.add("order")
            terms = set(_terms(s)) - _BACKGROUND
            shared = {w for w in terms if topics[w] > 1}
            if not tags and not shared:
                continue
            quality = (b-a)/13 + (a in self._hard) + (b in self._hard)
            quality += 2 * (a == 0 or b == n)
            quality += min(5, len(shared) / 2) + min(4, len(shared & opening))
            quality += 2 * len(tags) + 2 * bool(_CONDITION.search(s))
            quality += 2 * bool(tags & {"outcome", "basis", "bound"})
            candidates[a, b] = quality, tags, shared
        # Prefer a distinct contribution at each location. Repetition alone
        # should not allow one section to claim all four spaces.
        selected, roles, covered = [], set(), set()
        for _ in range(4):
            def priority(key):
                score, tags, words = candidates[key]
                new = tags - roles
                score += 6 * len(new) + min(4, len(words - covered) / 2)
                for chain in _STORIES:
                    if roles.intersection(chain) and new.intersection(chain):
                        score += 4
                if selected:
                    dist = min(abs(key[0]-s[0]) for s in selected)
                    score += min(4, dist/100) + min(4, len(words & covered))
                return score, -key[0]
            if not candidates:
                return []
            a, b = max(candidates, key=priority)
            _, tags, words = candidates[a, b]
            selected.append((a, b))
            roles.update(tags)
            covered.update(words)
            candidates = {s: v for s, v in candidates.items() if (s[1] <= a or s[0] >= b)
                          and text[s[0]:s[1]] != text[a:b]}
        old = ["".join(p["quote"] for p in row["parts"]) for row in picks[:2]]
        present = set().union(*(_roles(s) for s in old))
        complete = [set(chain) for chain in _STORIES if set(chain) <= roles]
        # Only split continuous evidence for a concrete gain. In particular,
        # don't displace a visual instruction with snippets of the introduction.
        if (present - roles) & {"claim", "bound", "outcome"}:
            return []
        missing = (roles - present) & _CHAIN.keys()
        visual = any("visual_context" in p["signals"] for p in picks[:2])
        enriched = bool(complete and missing) or ({"basis", "bound", "compare", "quantity"} <= roles
                                                  and not visual and "claim" not in present)
        if picks and all("comparison" in item["signals"] and "quantity" not in item["signals"]
                         for item in picks[:2]):
            return []
        if len(picks) >= 2 and (not enriched or (visual and not roles >= {"basis", "claim", "bound"})):
            return []
        return sorted(selected)

    def overview(self):
        """Two display cards. Each cited passage retains its own location."""
        result = self.select(3)
        items = result["items"]
        layout = self._alternating()
        if not layout:
            # For a measured change, give the action and the outcome a full
            # card each. Keep the setup if it carries a distinct restriction.
            summary = self._distant(items)
            conclusion = self._conclusion(items, measured=bool(summary))
            if summary and conclusion:
                def scope(groups):
                    return set().union(*(_roles(self._text[a:b]) for group in groups for a, b in group))
                if (scope(summary) - scope(conclusion)) & {"bound", "claim"}:
                    conclusion = []
            layout = conclusion or summary
        if not layout:
            spans = self._bridge(items) or self._details(items)
            if spans:
                mid = len(spans) // 2
                layout = [spans[:mid], spans[mid:]]
        visible, folded = items[:2], items[2:]
        if layout:
            intervals = [iv for group in layout for iv in group]
            def passage(a, b):
                return dict(signals=["context"], review=self._warnings(a, b) + ["check_context"],
                            parts=self._parts(a, b))
            visible = []
            for group in layout[:2]:
                a, b = group[0]
                row = passage(a, b)
                if len(group) == 2:
                    c, d = group[1]
                    if b == c and b not in self._cuts:
                        row = passage(a, d)
                    else:
                        row["following"] = passage(c, d)
                visible.append(row)
            folded = [passage(*layout[2][0])] if len(layout) > 2 else []
            if not folded:
                # Prefer a missing explanation to a second rendering of the
                # same premise. A folded passage is never used in a blind read.
                present = set().union(*(_roles(self._text[a:b]) for a, b in intervals))
                picked = set().union(*(set(_terms(self._text[a:b])) for a, b in intervals)) - _BACKGROUND
                def contribution(row):
                    piece = "".join(p["quote"] for p in row["parts"])
                    extra = _roles(piece) - present
                    matches = set(_terms(piece)) & picked
                    return bool(matches), len(extra), len(matches)
                for row in items:
                    refs = row["parts"]
                    a = self._starts[refs[0]["block"]] + refs[0]["lo"]
                    b = self._starts[refs[-1]["block"]] + refs[-1]["hi"]
                    if all(b <= i or a >= j for i, j in intervals):
                        folded.append(row)
                folded = sorted(folded, key=contribution, reverse=True)[:1]
        lines = []
        for row in visible:
            fragments = [row] + ([row["following"]] if "following" in row else [])
            line = _GAP.join("".join(self.resolve(p)["quote"] for p in bit["parts"]) for bit in fragments)
            _require(len(line) <= MAX_WINDOW)
            lines.append(line)
        notice = "" if visible else "〔提示〕没有提取到完整语句，无法据此判断，请核对原片。"
        return dict(state="evidence" if visible else "insufficient", visible=visible,
                    folded=folded, lines=lines, notice=notice)

    def focus(self, question, limit=2):
        """Find context for a later question. A match is not an answer."""
        _limit(limit)
        _require(isinstance(question, str) and 1 <= len(question) <= 512 and question.strip())
        terms = set(_terms(question)) - _PROMPT_WORDS
        if not terms:
            return []
        if len(self._text) <= MAX_WINDOW and len(self._regions) == 1:
            if terms.isdisjoint(_terms(self._text)) or _NOISE.search(self._text):
                return []
            return [dict(signals=["context"], review=self._warnings(0, len(self._text)) + ["check_context"],
                         parts=self._parts(0, len(self._text)))]
        return self._contexts(limit, terms)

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
        card = src.overview()
        card["hits"] = src.find(data["query"]) if "query" in data else []
        if "question" in data:
            card["related"] = src.focus(data["question"])
        return card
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
    if action == "focus":
        return {"related": src.focus(data.get("question"), data.get("limit", 2))}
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
