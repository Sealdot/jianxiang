"""Self-contained regression tests. All transcripts are fictional."""
import json
from pathlib import Path
import random
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from evidence import MAX_CHARS, MAX_WINDOW, Transcript, request
import blind


def speech(*lines):
    return [dict(start=5*i, words=w) for i, w in enumerate(lines)]


def join_parts(parts):
    return "".join(p["quote"] for p in parts)


def flattened(result):
    return [join_parts(item["parts"]) for item in result["items"]]


class Selection(unittest.TestCase):
    def test_negation_survives_at_a_timestamp_cut(self):
        for qualifier in ("不要", "不能", "并非", "禁止", "不建议", "不要 "):
            src = Transcript(speech("说明书要求" + qualifier, "把压力增加到 75 度后再启动设备。"))
            pick = src.select(1)["items"][0]
            self.assertTrue(join_parts(pick["parts"]).startswith(qualifier))
            self.assertEqual(pick["parts"][0]["block"], 0)

    def test_long_window_keeps_original_negation(self):
        # The old 46-character lead started right after the two-character modifier.
        prefix = "不能" + "沿着边缘反复加热" * 5 + "打开所有开关"
        body = "如果温度超过 12 度就立即停止。"
        words = "介绍普通装置" * 15 + prefix + body.rstrip("。") + "补充条件" * 42
        result = Transcript(speech(words)).select(1)
        self.assertIn(prefix, flattened(result)[0])
        self.assertLessEqual(len(flattened(result)[0]), MAX_WINDOW)

    def test_decimal_and_limit_across_blocks(self):
        for left, right, target in [
            ("平均温差是 12.", "65 度时需要再次确认温度。", "12.65 度"),
            ("作业时间最多", "30 分钟，超时请停止运行。", "最多30 分钟"),
            ("等待时间不超过", "12 分钟后重新核对。", "不超过12 分钟"),
        ]:
            sentences = flattened(Transcript(speech(left,right)).select())
            for text in sentences:
                self.assertIn(target, text)
            self.assertTrue(sentences)

    def test_qualifier_cannot_cross_silence(self):
        src = Transcript([dict(start=0,words="上一段说不要"),dict(start=200,words="压力超过 20 度就关闭气阀。")])
        items = src.select()["items"]
        self.assertTrue(items)
        self.assertTrue(all(p["block"]==1 for i in items for p in i["parts"]))

    def test_sequential_steps_outrank_incidental_counts(self):
        result = Transcript(speech("一共用了 12 张纸和 24 张标签。","第一步放下托盘。",
                                   "第二步将纸张对齐并盖紧。")).select(2)
        self.assertEqual(flattened(result), ["第一步放下托盘。","第二步将纸张对齐并盖紧。"])

    def test_non_numeric_reasons_and_cases_are_source_bound(self):
        for text in ("我建议使用厚纸，因为薄纸的边缘容易开裂。", "有一次相纸受潮，后来发现封套边缘没有压紧。"):
            src = Transcript(speech(text))
            item = src.select(1)["items"][0]
            self.assertEqual(src.resolve(item["parts"][0])["quote"], text)

    def test_budget_after_intro_and_detour(self):
        src = Transcript(speech("工作室每天整理成百上千张图片，摄影师有时也来帮忙。",
                                "本周给分类器设置了三批不同的海报。",
                                "如果磁盘可用容量低于 7 GB，就暂停写入，等待清理缓存。"))
        result = src.select()
        self.assertEqual(result["state"], "evidence")
        self.assertTrue(any("低于 7 GB" in q and "暂停写入" in q for q in flattened(result)))

    def test_two_steps_in_same_long_unpunctuated_block(self):
        a = "第一步把织物压平并画好样式"
        b = "第二步把彩色丝线沿标记穿过织物"
        text = "今天聊装帧" + a + "沿着原来的位置反复对齐边角" * 16 + b
        src = Transcript(speech(text))
        parts = [item["parts"][0] for item in src.select()["items"]]
        targets = [next(p for p in parts if x in p["quote"]) for x in (a, b)]
        self.assertEqual([p["start"] for p in targets], [0, 0])
        self.assertNotEqual(targets[0]["id"], targets[1]["id"])
        self.assertEqual(targets[1]["lo"], text.index(b))
        self.assertIn(b, src.resolve(targets[1])["words"])

    def test_step_homophone_keeps_original_and_requires_context(self):
        lines = speech("第一步把绳子的两头系好。", "第二部把绳子绕木桩一圈固定。")
        src = Transcript(lines)
        hits = [i for i in src.select()["items"] if "verify_step" in i["review"]]
        self.assertEqual(len(hits), 1)
        self.assertIn("第二部", join_parts(hits[0]["parts"]))
        self.assertNotIn("第二步", join_parts(hits[0]["parts"]))
        self.assertEqual(Transcript(speech("这是这个动画系列的第二部短片。")).select()["items"], [])

    def test_numbers_preserve_units_comparison_and_workload(self):
        line = "同一批压缩 48 张图，甲工具用了 9.25 秒，乙工具花了 11.4 秒。"
        result = Transcript(speech(line)).select()
        self.assertIn(line, flattened(result))
        self.assertIn("verify_names_and_units", result["items"][0]["review"])

    def test_split_quantity_and_consequence_across_blocks(self):
        src = Transcript(speech("当水箱刻度达到 24", "升时，就立即关闭阀门。"))
        item = src.select()["items"][0]
        self.assertEqual([x["block"] for x in item["parts"]], [0, 1])
        self.assertIn("24升", join_parts(item["parts"]))
        self.assertIn("关闭阀门", join_parts(item["parts"]))

    def test_short_complete_steps_and_hollow_phrases(self):
        src = Transcript(speech("第一步画出纸样。第二步沿线剪下两个圆片。"))
        self.assertEqual(flattened(src.select()), ["第一步画出纸样。", "第二步沿线剪下两个圆片。"])
        self.assertFalse(Transcript(speech("第一步就是这样。第二步。")).select()["items"])

    def test_step_heading_at_end_of_block(self):
        lines = speech("第一步先用纸板画出轮廓。第二步", "沿标线裁开两片花瓣。")
        result = Transcript(lines).select()
        self.assertIn("第二步沿标线裁开两片花瓣。", flattened(result))
        self.assertEqual(len(result["items"]), 2)

    def test_dangling_predicate_keeps_the_action(self):
        lines = speech("当库存低于三箱，就自动", "联系仓库补货。")
        result = Transcript(lines).select()
        self.assertEqual(flattened(result), ["当库存低于三箱，就自动联系仓库补货。"])
        self.assertFalse(Transcript(lines[:1]).select()["items"])
        lines[1]["start"] = 200
        self.assertFalse(Transcript(lines).select()["items"])

    def test_prefer_comparison_with_a_basis_to_isolated_figures(self):
        lines = speech("前两个版本测试了两种背景，支持率有 40% 和 50%。",
                       "在同一块样板上测试两种涂层，厚度分别为 0.72 毫米和 0.93 毫米。")
        result = Transcript(lines).select(1)
        self.assertIn("同一块样板", flattened(result)[0])

    def test_same_block_homophone_does_not_hide_a_second_action(self):
        lines = speech("第一步准备装饰用的软垫，第二部确认扣件朝外再缝合。")
        result = Transcript(lines).select()
        self.assertEqual(len(result["items"]), 2)
        self.assertIn("verify_step",result["items"][1]["review"])

    def test_ranges_do_not_cross_silence(self):
        src = Transcript([dict(start=0, words="如果刻度达到 24"), dict(start=60, words="升时，就关机。")])
        self.assertFalse(src.find("24升"))
        self.assertFalse(src.select()["items"])

    def test_distinction_without_measurements(self):
        src = Transcript(speech("调色的关键是区分亮度和饱和度，画面明亮不代表颜色鲜艳。"))
        self.assertIn("distinction", src.select()["items"][0]["signals"])

    def test_abstain_and_ignore_untrusted_metadata(self):
        for line in ("", "呃，好像是这样，然后这个那个。", "那个礼物后来交给他了但是有些",
                     "第一步，嗯，就是这个。", "如果对方还没有提交文件就", "欢迎关注我，第二步购买我们的课程。",
                     "只要付款就可以领取赠品，私信下单。", "大家好，接下来是第二步。"):
            r = request(dict(speech=speech(line) if line else [], title="如果温度高于20度就关掉冷气",
                             picks=[{"quote": "invented"}]))
            self.assertEqual(r, {"state": "insufficient", "items": []})

    def test_call_to_action_does_not_swallow_factual_sentence(self):
        src = Transcript(speech("先点赞再播放，记得关注我。第一步用画笔刷一层透明底漆。"))
        self.assertEqual(flattened(src.select()), ["第一步用画笔刷一层透明底漆。"])

    def test_limit_and_determinism(self):
        src = Transcript(speech("第一步折好一条横线。第二步轻轻按压纸角。第三步翻转整个纸张。"))
        self.assertEqual(src.select(), src.select())
        self.assertEqual(len(src.select(1)["items"]), 1)
        self.assertEqual(len(src.select(3)["items"]), 3)
        for n in (0, True, 21, None):
            with self.assertRaises(ValueError):
                src.select(n)


class Context(unittest.TestCase):
    def test_long_recording_retains_reported_outcome(self):
        start = "之前温室的雨水桶经常溢水，我把温室的雨水桶接到了一个备用水箱。"
        result = "最终温室的雨水桶不再溢水，备用水箱里的水还可以留着浇花。"
        aside = "再来看玻璃门旁边的标志，走廊上每周都会换一张植物说明卡。" * 66
        index = Transcript(speech(start, aside, result))
        self.assertIn(start, index.overview()["lines"][0])
        self.assertIn(result, index.overview()["lines"][1])

    def test_long_explanation_links_a_reason_to_a_late_exception(self):
        claim = "我建议把室内橡木架直接上蜡，保留橡木的原色，室内的木架也容易保养。"
        reason = "因为橡木架表面打蜡之后不容易沾上灰尘，用软布擦去浮灰就足够了。"
        limit = "但是这个办法只适合室内橡木架，放在室外的木架不能只靠上蜡防水。"
        other = "随后记录下一次检查的日期和陈列室的布置方式。" * 32
        src = Transcript(speech(claim, other, reason, other, limit, other))
        view = src.overview()
        self.assertIn(claim, view["lines"][0])
        self.assertIn("不容易沾上灰尘", view["lines"][1])
        self.assertIn("不能只靠上蜡防水", view["lines"][1])

    def test_commentary_follows_the_described_sample(self):
        demo = "A long reading sample using several different words to check speech clarity. "
        a = "第一台收音机的音色偏亮，播报新闻时语速较快，下面播放一段收音机样音。"
        b = "第二台收音机的音色偏柔和，播放讲解时语速较慢，接下来听第二段收音机样音。"
        c = "我推荐第二台收音机听讲解，因为音色较柔和，长时间收听更舒服。"
        source = a + demo + b + demo + c + demo + "下面再聊另一款音箱，缺点是太重。"
        src = Transcript(speech(source))
        self.assertEqual(src.overview()["lines"], [a, b+" … "+c])
        other = "这份清单需要打印出来，送到资料室放进纸箱，在外面贴上编号。"
        self.assertFalse(Transcript(speech(source.replace(b, other)))._alternating())

    def test_alternating_sources_do_not_lose_a_negative_preamble(self):
        demo = "Here is a long independent sample passage for the listening comparison. "
        a = "这款书架音箱的低音比较沉，接下来听书架音箱在小房间的表现。"
        b = "另一款书架音箱的低音没那么沉，在小房间表现也不一样。" * 4
        c = "请注意我不是说低音越多越好。我推荐另一款书架音箱的前提是房间很小、桌面距离近、音量开得比较低。"
        src = Transcript(speech(a, demo, b, demo, c, demo))
        self.assertEqual(src.overview()["lines"], [a, b])
        self.assertEqual(join_parts(src.overview()["folded"][0]["parts"]), c)

    def test_bridge_keeps_the_intervening_action(self):
        start = "今天说说浇水用的蓄水瓶如何摆放。把准备好的瓶子放稳。" * 5
        middle = "一定要先把棉绳两端浸湿，接着把长的一端埋进花盆，另一端放入瓶底。"
        end = "结果花盆的土一直保持湿润，因为棉绳在缓慢吸水。" * 8
        src = Transcript(speech(start, middle, end))
        view = src.overview()
        self.assertEqual(len(view["lines"]), 2)
        self.assertIn(middle, "".join(view["lines"]))
        self.assertIn("保持湿润", "".join(view["lines"]))
        self.assertTrue(all(len(s) <= MAX_WINDOW for s in view["lines"]))

    def test_preview_never_loses_qualification_to_fill_a_gap(self):
        start = "我建议先准备两份底稿，因为浸水后容易变形。" * 6
        middle = "桌面需要垫上透明板，靠窗的纸张需要阴干。" * 9
        end = "不过这个方法仅限薄纸，不能用于厚纸板。"
        src = Transcript(speech(start, middle, end))
        shown = "".join(src.overview()["lines"])
        self.assertIn("我建议", shown)
        self.assertIn("不能用于厚纸板", shown)

    def test_separated_evidence_preserves_each_source(self):
        detour = "店里窗台上摆着一排小松树，店员每周去搬一次花盆。" * 5
        statements = [
            "我认为旧书应该先修书脊，处理完书脊再装封面。因为书脊会影响开合，翻页时容易破损。",
            "上次我把旧书换成了棉线装订，重新调整了书脊厚度，操作很费力。",
            "结果翻了三百次也没有掉页，旧书开合明显改善。书脊也比原来的耐用。",
            "不过这个办法只适合线装的旧书，不能用来处理散页，必须另外处理。",
        ]
        base = dict(speech=[dict(start=i*60, words=s+detour) for i, s in enumerate(statements)],
                    scope="books", source={"title": "Repair", "url": "https://example.org/book"})
        view = request(dict(base, action="preview"))
        self.assertEqual(len(view["lines"]), 2)
        self.assertEqual(view["notice"], "")
        text = "".join(view["lines"])
        for detail in ("因为书脊会影响开合", "换成了棉线装订", "没有掉页", "只适合线装"):
            self.assertIn(detail, text)
        for i, row in enumerate(view["visible"]):
            line = view["lines"][i]
            self.assertLessEqual(len(line), MAX_WINDOW)
            first, second = row["parts"], row["following"]["parts"]
            self.assertEqual(line, join_parts(first) + " … " + join_parts(second))
            for j, refs in enumerate((first, second)):
                quote = request(dict(base, action="quote", parts=refs))
                self.assertEqual(quote["start"], 60 * (2*i+j))
            with self.assertRaises(ValueError):
                request(dict(base, action="quote", parts=first+second))
        self.assertEqual(view, request(dict(base, action="preview", required="松树", old=["松树"])))

    def test_missing_evidence_is_a_notice_not_a_quote(self):
        view = Transcript(speech("呃，那个。")).overview()
        self.assertEqual(view["visible"], [])
        self.assertEqual(view["lines"], [])
        self.assertIn("无法据此判断", view["notice"])

    def test_recovery_and_outcome_despite_repeated_intro(self):
        intro = "说起印刷店，同一批纸张总是会卡住，最开始我也很头疼。" * 8
        process = "有一次我把印刷机拆开，换成了带沟槽的进纸轮，重新调好了进纸轮压力。"
        detail = "那天还在整理仓库里的旧纸箱和送货记录。" * 17
        outcome = "结果连续印了三天，印刷机再也没有卡纸。旧进纸轮则留在备件柜里。"
        src = Transcript(speech(intro, process, detail, outcome))
        pair = flattened(src.select(2))
        self.assertIn("换成了带沟槽的进纸轮", pair[0])
        self.assertIn("再也没有卡纸", pair[1])
        self.assertEqual(pair[:1], flattened(src.select(1)))

    def test_claim_reason_and_qualification_across_silence(self):
        claim = "我建议用棉纸保存干花，因为棉纸能吸走多余的水分，减轻花瓣黏连。"
        caveat = "这个做法只适合干花，并不适用于鲜花，鲜花必须另外处理。"
        src = Transcript([dict(start=0, words=claim + "同时带上一本画册。" * 22),
                          dict(start=90, words="这些工具放在木盒里。" * 18 + caveat)])
        pair = src.select()
        first, second = flattened(pair)[:2]
        self.assertIn(claim, first)
        self.assertIn(caveat, second)
        for i, item in enumerate(pair["items"][:2]):
            self.assertEqual({src.resolve(p)["block"] for p in item["parts"]}, {i})

    def test_brief_demo_does_not_invent_a_name(self):
        text = "大家看这个位置，具体叫什么名字我记不清了。"
        result = Transcript(speech(text)).select()
        self.assertEqual(flattened(result), [text])
        self.assertIn("check_visual", result["items"][0]["review"])
        self.assertIn("verify_names_and_units", result["items"][0]["review"])

    def test_pair_keeps_subjects_attached_to_their_measurements(self):
        a = ("明信片外盒宽 95 毫米，适合旧的相册。换个展架看一下背面。"
             "一个木质笔盒标准宽 13 厘米，适合短铅笔，里面留有额外的空隙，摆放的时候记得把铅笔先推进去再按下盖子。")
        b = "另一款金属笔盒宽 160 毫米，侧边有凹槽，可以收纳较长的铅笔。"
        src = Transcript([dict(start=0, words=a), dict(start=60, words=b)])
        pair = src.select(2)
        self.assertEqual(flattened(pair), [a[a.index("一个木质"):], b])
        self.assertEqual(flattened(src.select(1)), flattened(pair)[:1])
        for n, item in enumerate(pair["items"]):
            self.assertEqual([src.resolve(part)["block"] for part in item["parts"]], [n])
            self.assertIn("verify_names_and_units", item["review"])
        self.assertEqual(flattened(src.select())[:2], flattened(pair))

    def test_incompatible_units_or_labels_do_not_form_a_pair(self):
        a = "相册宽 19 厘米，摆在前方的架子上。一个皮制书套宽 15 厘米，背面有压纹，有边缘装饰，采用双线缝制。"
        for b in ["另一款布制书套重 37 克，带有流苏，需要手洗晾干。",
                  "另一款笔袋规格为 190 毫米，能放下带有尾夹的钢笔。"]:
            idx = Transcript([dict(start=0, words=a), dict(start=61, words=b)])
            self.assertIsNone(idx._subject_pair((0, len(a))))

    def test_complete_reason_across_blocks_and_qualifier(self):
        lines = ["我建议先保存源文件。", "因为压缩后无法恢复图层。", "除非已经备份，", "否则不要直接替换原稿。"]
        idx = Transcript(speech(*lines))
        self.assertEqual(flattened(idx.select()), ["".join(lines)])
        self.assertEqual(len(idx.select()["items"][0]["parts"]), 4)

    def test_compact_comparison_preserves_both_outcomes(self):
        a = "用同一盏灯比较，第一组只在室外测量。" + "重复相同动作并登记。" * 8
        b = "第二组也在室外，但换了底纸。" + "每隔三秒读取一次。" * 8 + "结果只在侧光下明显。"
        idx = Transcript(speech(a,b))
        selected = flattened(idx.select(2))
        self.assertEqual("".join(selected), a+b)
        self.assertTrue(all(len(s) <= MAX_WINDOW for s in selected))
        self.assertEqual(selected[:1],flattened(idx.select(1)))

    def test_no_partial_threshold(self):
        for value in ("不超过 18.75 分钟", "不要打开所有开关", "最高 0.375 毫米"):
            for shift in range(10):
                a = "保持表面平整。" * 19 + "纸" * shift
                text = a + value + "，待表面稳定后记录变化。" + "再检查其余部分。" * 8
                selected = flattened(Transcript(speech(text)).select(2))
                self.assertIn(value, "".join(selected))
                self.assertTrue(any(value in s for s in selected))

    def test_length_and_silence_do_not_join_unrelated_facts(self):
        one = "第一批用时 12.45 秒，采用冷启动。" * 6
        two = "我建议先清空缓存，因为同一张照片会被重复处理。" * 6
        idx = Transcript([dict(start=0,words=one),dict(start=112,words=two)])
        for item in idx.select()["items"] + idx.focus("为什么先清空缓存？"):
            self.assertEqual(len({p['block'] for p in item['parts']}), 1)
        self.assertTrue(idx.select()["items"])

    def test_context_surfaces_caveats(self):
        result = Transcript(speech("大家看这个位置，好像叫涂层片，具体型号我记不清了。" +
                                   "我只展示颜色变化，室外效果还没测过，无法判断是否耐用。")).select()
        item = result["items"][0]
        self.assertTrue({"check_visual", "verify_names_and_units", "check_context"} <= set(item["review"]))

    def test_signal_precedes_contiguous_actions(self):
        text = "随手记下散步时看到的纸片。" * 18
        focus = "第一步先打开设置并找到纸张。第二步选择厚纸，点击确认。最后可以看到托盘已就绪。"
        idx = Transcript(speech(text, focus, "小路旁的植物又开花了。" * 23))
        self.assertIn(focus, "".join(flattened(idx.select(2))))
        seen = set()
        for item in idx.select()["items"]:
            for p in item['parts']:
                offsets = {(p['block'],i) for i in range(p['lo'],p['hi'])}
                self.assertFalse(seen & offsets)
                seen |= offsets

    def test_question_does_not_affect_automatic_picks(self):
        base = dict(speech=speech("我认为先拍室外的照片，因为光线比较稳定。" * 13,
                                 "观察到的反光只在样板右边。先换底纸，再看划痕。",
                                 "观察窗外的颜色。" * 29), scope="lab",
                    source={"title":"装帧","url":"https://example.org/lab"})
        auto = request(dict(base,action="preview"))
        q = "反光在样板的哪个位置？"
        focused = request(dict(base,action="preview",question=q))
        hits = focused.pop("related")
        self.assertEqual(auto,focused)
        self.assertEqual(request(dict(base,action="select")),
                         request(dict(base,action="select",question=q,required="纸片")))
        self.assertTrue(any("反光" in join_parts(h["parts"]) for h in hits))
        for hit in hits:
            citation = request(dict(base,action="quote",parts=hit["parts"]))
            self.assertIn("https://example.org/lab",citation["markdown"])
            with self.assertRaises(ValueError):
                request(dict(base,scope="other",action="quote",parts=hit["parts"]))

    def test_focus_no_guesses(self):
        sp = speech("我把样板收好了，压痕只出现在背面。")
        self.assertFalse(request(dict(speech=sp,action="focus",question="二维码在哪里？"))["related"])
        self.assertEqual(join_parts(Transcript(sp).focus("压痕")[0]["parts"]),sp[0]["words"])
        for bad in (" ",1,True,[],None,"灰"*513):
            with self.assertRaises(ValueError):
                Transcript(sp).focus(bad)

    def test_only_source_content_no_advertisements(self):
        ad = "点击头像领取资料。" * 30
        idx = Transcript(speech(ad))
        self.assertFalse(idx.select()["items"])
        self.assertFalse(idx.focus("资料"))


class Retrieval(unittest.TestCase):
    def test_full_text_even_without_recommendation(self):
        src = Transcript(speech("玻璃窗里飞过了一片枫叶。"))
        self.assertEqual(src.select()["state"], "insufficient")
        self.assertEqual(join_parts(src.find("枫叶")[0]["matches"][0]), "枫叶")

    def test_find_cross_block_and_keep_part_identity(self):
        src = Transcript(speech("晾晒室内的相对湿度超过 ６８", "％，就暂停下一轮喷雾。"))
        result = src.find(["暂停", "68%"])
        self.assertEqual(len(result), 1)
        self.assertEqual([join_parts(x) for x in result[0]["matches"]], ["暂停", "６８％"])
        self.assertEqual([p["start"] for p in result[0]["matches"][1]], [0, 5])
        self.assertFalse(src.find(["暂停", "67%"]))

    def test_no_substring_numeric_or_regex_query(self):
        src = Transcript(speech("布料长 217厘米，宽 8.17厘米。按步骤记录。"))
        for query in ("17厘米", "8", "布料.*", "[步骤]", "7厘"):
            self.assertEqual(src.find(query), [])
        self.assertEqual(len(src.find("8.17 厘米")), 1)

    def test_repeated_phrases_have_distinct_spans(self):
        src = Transcript(speech("🔖第一张图记录晴天，第二张图也有晴天。"))
        result = src.find("晴天")
        self.assertEqual(len(result), 2)
        a, b = [x["matches"][0][0] for x in result]
        self.assertNotEqual(a["id"], b["id"])
        self.assertEqual(a["utf16"], [a["lo"]+1, 2])
        self.assertEqual(src.find("晴天", limit=1), result[:1])

    def test_literal_fold_original_and_utf16(self):
        line = "📐请核对标记  Ｌｅｎｓ １２ｍｍ  🔬。"
        src = Transcript(speech(line))
        part = src.find("lens12mm")[0]["matches"][0][0]
        self.assertEqual(part["quote"], "Ｌｅｎｓ １２ｍｍ")
        begin, size = part["utf16"]
        self.assertEqual(line.encode("utf-16-le")[2*begin:2*(begin+size)].decode("utf-16-le"),part["quote"])
        self.assertEqual(src.resolve(part)["words"], line)

    def test_altered_or_cross_version_reference_rejected(self):
        lines = speech("起初的颜色很淡，第二步添加一层灰色的纱。", "结尾变成灰蓝。")
        src = Transcript(lines, scope="example-a")
        ref = src.select()["items"][0]["parts"][0]
        self.assertEqual(request(dict(speech=lines, scope="example-a", part=ref, action="resolve"))["words"],lines[0]["words"])
        for changes in [dict(start=-1),dict(start=False),dict(id=""),dict(lo=-1),dict(hi=0),
                        dict(block=-1),dict(quote="另一段话"),dict(utf16=[0,0])]:
            with self.assertRaises(ValueError):
                src.resolve(dict(ref, **changes))
        with self.assertRaises(ValueError):
            Transcript(lines, scope="example-b").resolve(ref)
        lines[1]["words"] += "纸张晾干。"
        with self.assertRaises(ValueError):
            Transcript(lines, scope="example-a").resolve(ref)
        self.assertEqual(src.resolve(ref)["quote"], ref["quote"])

    def test_invalid_payload(self):
        for speech_data in [None, {}, ["invalid"], [dict(start=True, words="a")], [dict(start=-1, words="a")],
                            [dict(start=1, words=" ")], [dict(start=1, words="a"),dict(start=0,words="b")],
                            speech("x"*(MAX_CHARS+1))]:
            with self.assertRaises(ValueError):
                Transcript(speech_data)
        with self.assertRaises(ValueError):
            Transcript(speech("a","b"), ms=5000)
        for term in ["",[],[0],"   ",["one"]*7]:
            with self.assertRaises(ValueError):
                Transcript([]).find(term)

    def test_arbitrary_cuts_round_trip(self):
        rand = random.Random(13)
        line = "🧩拼图先核对颜色再区分四角。" + "记录拼图的编号和相邻关系。" * 12 + "如果进度超过 76%，就单独寻找边框。"
        for _ in range(55):
            cuts = [0] + sorted(rand.sample(range(1,len(line)), 10)) + [len(line)]
            lines = speech(*(line[a:b] for a,b in zip(cuts,cuts[1:])))
            src = Transcript(lines)
            for item in src.select()["items"] + src.find("超过76%"):
                self.assertLessEqual(len(join_parts(item["parts"])), MAX_WINDOW)
                for p in item["parts"]:
                    words = src.resolve(p)["words"]
                    self.assertEqual(p["quote"], words[p["lo"]:p["hi"]])
            self.assertEqual(len(src.find("超过76%")),1)


class Review(unittest.TestCase):
    def setUp(self):
        self.data = dict(speech=speech("第一步折好一条横线。第二步轻轻按压纸角。第三步翻转整个纸张。"),
                         scope="shelf/1", source={"title":"折纸 [示范]","url":"https://example.org/v/1"},
                         personal="secret", conclusion="made up")
        self.card = request(dict(self.data, action="preview"))
        self.row = dict(self.data, action="quote", parts=self.card["visible"][0]["parts"])

    def test_visible_and_folded(self):
        self.assertEqual([len(self.card[k]) for k in ("visible","folded")], [2, 1])
        self.assertEqual(request(self.row)["start"], 0)
        result = request(dict(self.row, selection=[0, 3]))["markdown"]
        self.assertEqual(result, "> 第一步\n\n— [折纸 \\[示范\\]](<https://example.org/v/1>) · 00:00 (transcript block)")

    def test_search_even_when_weak(self):
        data = dict(self.data, speech=speech("呃，那个礼物后来交给他了但是有些"))
        result = request(dict(data, action="preview", query="礼物"))
        self.assertEqual((result["state"],result["visible"],result["folded"]), ("insufficient",[],[]))
        selected = result["hits"][0]["matches"][0]
        self.assertTrue(request(dict(data,action="quote",parts=selected))["markdown"].startswith("> 礼物\n"))

    def test_validate_before_copy(self):
        for fields in (dict(scope="shelf/2"), dict(speech=speech("其他内容")),
                       dict(source={"title":"other", "url":"https://example.org/v/1"}),
                       dict(source={"title":"other", "url":"file:///etc"}),
                       dict(selection=[0,0]),dict(selection=[0,500]),dict(selection=[True,2]),
                       dict(parts=self.row["parts"]*2),dict(parts=[])):
            with self.assertRaises(ValueError):
                request(dict(self.row,**fields))
        self.row["parts"][0]["quote"] = "forged"
        with self.assertRaises(ValueError):
            request(self.row)

    def test_cross_block_time_and_utf16(self):
        data = dict(self.data, speech=speech("画个小","🌊浪花再折叠。"))
        spans = request(dict(data,action="preview",query="小🌊浪花"))["hits"][0]["matches"][0]
        result = request(dict(data,action="quote",parts=spans,selection=[1,3]))
        self.assertEqual((result["block"],result["start"],result["utf16"]), (1,5,[0,3]))
        self.assertTrue(result["markdown"].startswith("> 🌊浪\n"))
        self.assertIn("00:05",result["markdown"])


class MaskedTrial(unittest.TestCase):
    def setUp(self):
        rows = [dict(id=f"internal-{i}", group=blind.GROUPS[min(4, i//5)],
                     gap=sorted(blind.GAPS)[i%4], speech=speech(f"纸样编号{i}。第一步折好一条横线。"),
                     question="先折哪一条线？", required="横线", forbidden="竖线", anchor="折好一条横线",
                     old=[] if i == 0 else ["旧摘录"]) for i in range(30)]
        self.data = dict(excluded=[f"example-{i}" for i in range(5)],rows=rows)

    def test_masking_and_reveal(self):
        files = blind.prepare(self.data)
        self.assertNotIn("internal-",json.dumps(files["cards"]))
        self.assertNotIn("required", json.dumps(files["cards"]))
        self.assertNotIn("order", json.dumps(files["reference"]))
        self.assertEqual(sum([] in r["sides"] for r in files["cards"]["rows"]),1)
        sheet = dict(batch=files["cards"]["batch"],rows=[])
        for row in files["cards"]["rows"]:
            sheet["rows"].append(dict(item=row["item"],valid=[True,False],severe=[False,True],prefer="right"))
        result = blind.reveal(files["key"],sheet)
        for side, decoded in zip(files["key"]["order"],result["blind"]):
            self.assertEqual(decoded,[2,1,1,1] if side == 0 else [1,2,2,2])
        self.assertEqual(result["checks"],[0]*4)
        self.assertEqual(result["recall"],[[0,0]]*10)
        with self.assertRaises(ValueError):
            blind.reveal(files["key"],dict(sheet,batch="different"))
        sheet["rows"][-1]["severe"][1] = None
        with self.assertRaises(ValueError):
            blind.reveal(files["key"],sheet)

    def test_prevent_ineligible_replacement(self):
        for change in (dict(id="example-4"),dict(id="internal-2"),dict(required=""),
                       dict(anchor="not in transcript"),dict(group="weak"),dict(speech=self.data["rows"][5]["speech"])):
            with self.assertRaises(ValueError):
                blind.prepare(dict(self.data,rows=[dict(self.data["rows"][0],**change)]+self.data["rows"][1:]))
        with self.assertRaises(ValueError):
            blind.prepare(dict(self.data,rows=self.data["rows"][:-1]))
        with self.assertRaises(ValueError):
            blind.prepare(dict(self.data,rows=[dict(r,gap="fragment") for r in self.data["rows"]]))


class OfflineIO(unittest.TestCase):
    def test_stdio_and_error_redaction(self):
        cmd = [sys.executable, "-IBS", str(Path(__file__).with_name("evidence.py"))]
        payload = dict(speech=speech("重复录制了 26 遍，最终找到了合适的角度。"))
        proc = subprocess.run(cmd,input=json.dumps(payload).encode(), capture_output=True,check=True)
        self.assertEqual(json.loads(proc.stdout), request(payload))
        self.assertFalse(proc.stderr)
        bad = subprocess.run(cmd,input=b'{"speech":"synthetic-test-only"}',capture_output=True)
        self.assertEqual(bad.returncode,2)
        self.assertFalse(bad.stdout)
        self.assertNotIn(b"synthetic-test-only", bad.stderr)


if __name__ == "__main__":
    unittest.main()
