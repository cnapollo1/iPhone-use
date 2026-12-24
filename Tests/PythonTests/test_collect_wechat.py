"""Unit tests for scripts/collect_wechat.py pure helpers (no device/API needed)."""

import importlib.util
import struct
import sys
import unittest
import zlib
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "collect_wechat.py"


def load_module():
    spec = importlib.util.spec_from_file_location("collect_wechat", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def make_png(width, height, pixel_fn, filter_type=0):
    """Build a minimal 8-bit RGB PNG for brightness tests."""

    def chunk(ctype, data):
        return (
            struct.pack(">I", len(data))
            + ctype
            + data
            + struct.pack(">I", zlib.crc32(ctype + data) & 0xFFFFFFFF)
        )

    rows = bytearray()
    for y in range(height):
        row = bytes([c for x in range(width) for c in pixel_fn(x, y)])
        if filter_type == 0:
            rows.append(0)
            rows.extend(row)
        else:
            # 仅测试 filter type 0；其他类型交由实现处理
            rows.append(0)
            rows.extend(row)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(rows)))
        + chunk(b"IEND", b"")
    )


def item(text, x, y):
    return {"text": text, "x": x, "y": y}


class CollectWechatHelpers(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.m = load_module()

    # ---------- 屏蔽词 ----------

    def test_blocked_by_name_prefix(self):
        self.assertEqual(self.m.is_blocked_contact("公众号", None), "公众号")
        self.assertIsNotNone(self.m.is_blocked_contact("服务号通知中心", "hello"))
        self.assertIsNotNone(self.m.is_blocked_contact("腾讯新闻", "今日热点"))
        self.assertIsNone(self.m.is_blocked_contact("张三", "你好"))

    def test_blocked_by_summary_exact_only(self):
        self.assertEqual(self.m.is_blocked_contact("张三", "服务号"), "服务号")
        # 摘要只是包含关键词，不是完全匹配，不屏蔽真人
        self.assertIsNone(self.m.is_blocked_contact("郭宏伟", "这个是服务号推的"))
        self.assertIsNone(self.m.is_blocked_contact("郭宏伟", "服务号消息"))

    # ---------- 页面判定 ----------

    def test_chat_list_page(self):
        items = [
            item("微信", 90, 170),
            item("张三", 160, 300),
            item("10:30", 1000, 300),
            item("你好", 160, 390),
            item("微信", 60, 2310),
            item("通讯录", 230, 2310),
            item("发现", 430, 2310),
            item("我", 620, 2310),
        ]
        self.assertEqual(self.m.classify_page(items, 750, 2436), "chat_list")

    def test_chat_page(self):
        items = [
            item("微信", 80, 170),
            item("张三", 380, 170),
            item("你好呀", 300, 600),
            item("发送消息", 400, 2310),
            item("语音", 120, 2310),
        ]
        self.assertEqual(self.m.classify_page(items, 750, 2436), "chat")

    def test_chat_page_hold_speak(self):
        items = [
            item("张三", 380, 170),
            item("可按住 转文字", 400, 2238),
        ]
        self.assertEqual(self.m.classify_page(items, 750, 2436), "chat")

    def test_contact_profile_not_chat(self):
        items = [
            item("张三", 380, 500),
            item("微信号: zhangsan", 380, 900),
            item("备注和标签", 380, 1300),
            item("音视频通话", 300, 2000),
            item("发送消息", 300, 2100),
        ]
        self.assertEqual(self.m.classify_page(items, 750, 2436), "other")

    def test_other_page(self):
        items = [item("发现", 90, 170), item("朋友圈", 200, 400), item("视频号", 200, 520)]
        self.assertEqual(self.m.classify_page(items, 750, 2436), "other")

    # ---------- 会话行解析 ----------

    def test_parse_chat_rows(self):
        items = [
            item("微信", 90, 170),
            item("搜索", 300, 356),            # 顶部搜索框，应忽略
            item("已登录 Mac", 250, 528),      # 登录提示横幅，应忽略
            item("张三", 250, 698),
            item("08:57", 650, 690),           # 右侧时间列，不当作 Left 文本
            item("你好呀", 300, 775),
            item("李四", 250, 945),
            item("昨天 20:33", 650, 940),
            item("[图片]", 300, 1023),
            item("今天", 120, 1181),           # 头像内文字（x 很小），应忽略
            item("王五", 250, 1193),
            item("昨天 18:33", 650, 1181),
            item("在吗", 300, 1273),
            item("折叠置顶聊天", 250, 2057),   # 折叠置顶行，应忽略
            item("微信", 60, 2310),
            item("通讯录", 230, 2310),
            item("发现", 430, 2310),
            item("我", 620, 2310),
        ]
        rows = self.m.parse_chat_rows(items, 750, 2436)
        self.assertEqual([r.name for r in rows], ["张三", "李四", "王五"])
        self.assertEqual(rows[0].summary, "你好呀")
        self.assertEqual(rows[1].summary, "[图片]")
        self.assertEqual(rows[2].summary, "在吗")
        # 点击点取昵称中心
        self.assertEqual((rows[0].x, rows[0].y), (250, 698))

    def test_parse_chat_rows_ignores_empty(self):
        self.assertEqual(self.m.parse_chat_rows([], 750, 2436), [])

    # ---------- 标题匹配 ----------

    def test_title_match_truncated(self):
        items = [item("很长很长的群聊名称…", 380, 170)]
        self.assertTrue(self.m.title_matches(items, 2436, "很长很长的群聊名称"))
        # 不相关标题不匹配
        self.assertFalse(self.m.title_matches(items, 2436, "张三"))

    def test_title_match_normal(self):
        items = [item("张三", 380, 170), item("发送消息", 400, 2310)]
        self.assertTrue(self.m.title_matches(items, 2436, "张三"))
        self.assertFalse(self.m.title_matches(items, 2436, "李四"))

    def test_title_match_arrow_merged_and_member_count(self):
        # 真机 OCR：返回箭头与标题合并 + 群人数后缀；列表名被截断为 xxxx..
        items = [item("＜ C#单机版-井下风险智能识（6）Q", 487, 202)]
        self.assertTrue(self.m.title_matches(items, 2436, "C#单机版-井下风险.."))

    def test_group_fallback_title(self):
        items = [item("<", 67, 197), item("群聊（4）", 563, 200)]
        self.assertTrue(self.m.is_group_fallback_title(items, 2436))
        self.assertFalse(self.m.is_group_fallback_title([item("张三", 380, 200)], 2436))

    def test_save_screenshot_dedupes_same_bytes(self):
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "raw"
            collector = self.m.WeChatCollector(
                api=None, device="dev", out_dir=out, limit=10,
                screens_per_chat=1, report_path=Path(tmp) / "r.json",
            )
            collector._load_existing_hashes()
            png = make_png(4, 4, lambda x, y: (240, 240, 240))
            first = collector._save_screenshot(png)
            second = collector._save_screenshot(png)
            self.assertIsNotNone(first)
            self.assertIsNone(second)
            self.assertEqual(collector.stats.collected, 1)
            self.assertEqual(collector.stats.duplicates, 1)
            self.assertEqual(len(list(out.glob("*.png"))), 1)

    def test_check_light_mode_rejects_dark(self):
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            collector = self.m.WeChatCollector(
                api=None, device="dev", out_dir=Path(tmp) / "raw", limit=10,
                screens_per_chat=1, report_path=Path(tmp) / "r.json",
            )
            dark = make_png(8, 8, lambda x, y: (20, 20, 20))
            capture = self.m.Capture(png=dark, ocr={}, width=8, height=8, screen_hash="")
            with self.assertRaises(self.m.CollectError):
                collector.check_light_mode(capture)
            light = make_png(8, 8, lambda x, y: (240, 240, 240))
            capture = self.m.Capture(png=light, ocr={}, width=8, height=8, screen_hash="")
            collector.check_light_mode(capture)  # 不抛异常

    # ---------- 聊天页翻页 ----------

    def test_collect_chat_swipes_down_and_stops_when_unchanged(self):
        import tempfile

        mod = self.m

        class FakeApi:
            def __init__(self):
                self.swipes = []
                self.captures = [
                    {"items": [item("旧消息A", 200, 600), item("新消息B", 200, 1500)]},
                    {"items": [item("更早消息C", 200, 600), item("旧消息A", 200, 1500)]},
                    {"items": [item("更早消息C", 200, 600), item("旧消息A", 200, 1500)]},
                ]
                self.idx = 0

            def swipe(self, device, points, duration=0.35):
                self.swipes.append(points)

            def capture(self, device):
                ocr = self.captures[min(self.idx, len(self.captures) - 1)]
                self.idx += 1
                png = make_png(4, 4, lambda x, y: (240, 240, 240)) + bytes([self.idx])
                return mod.Capture(png=png, ocr=ocr, width=1125, height=2436, screen_hash="")

        with tempfile.TemporaryDirectory() as tmp:
            api = FakeApi()
            collector = self.m.WeChatCollector(
                api=api, device="dev", out_dir=Path(tmp) / "raw", limit=10,
                screens_per_chat=3, report_path=Path(tmp) / "r.json",
            )
            collector._load_existing_hashes()
            first = self.m.Capture(
                png=make_png(4, 4, lambda x, y: (240, 240, 240)),
                ocr=api.captures[0], width=1125, height=2436, screen_hash="")
            # 模拟 FakeApi 从第二屏开始返回
            api.idx = 1
            added = collector._collect_chat("测试会话", first)
            self.assertEqual(added, 2)  # 第 3 屏与第 2 屏相同 → 不保存
            self.assertEqual(len(api.swipes), 2)
            for points in api.swipes:
                self.assertLess(points[0][1], points[1][1])  # 下滑：y 变大

    # ---------- 会话名去重 ----------

    def test_chat_dedupe_key_ignores_truncation_variants(self):
        variants = [
            "广东新花电子@ZYQ9..Q",
            "广东新花电子@ZYQ9⋯",
            "广东新花电子@ZYQ9...",
            "广东新花电子 @ZYQ9..",
        ]
        keys = {self.m.chat_dedupe_key(v) for v in variants}
        self.assertEqual(keys, {"广东新花电子@ZYQ9"})
        self.assertTrue(self.m.chat_names_equivalent("广东新花电子@ZYQ9..Q", "广东新花电子@ZYQ9⋯"))
        # 未截断的不同会话不应被合并
        self.assertNotEqual(self.m.chat_dedupe_key("无限网络宛宛◎无限软件"),
                            self.m.chat_dedupe_key("无限网络宛宛®无限软件"))

    # ---------- PNG 亮度 ----------

    def test_png_brightness_light(self):
        png = make_png(8, 8, lambda x, y: (240, 240, 240))
        luma = self.m.png_average_luma(png)
        self.assertIsNotNone(luma)
        self.assertAlmostEqual(luma, 240.0, delta=2)

    def test_png_brightness_dark(self):
        png = make_png(8, 8, lambda x, y: (20, 20, 20))
        luma = self.m.png_average_luma(png)
        self.assertIsNotNone(luma)
        self.assertAlmostEqual(luma, 20.0, delta=2)
        self.assertLess(luma, self.m.DARK_MODE_LUMA_THRESHOLD)

    def test_png_brightness_invalid(self):
        self.assertIsNone(self.m.png_average_luma(b"not a png"))


if __name__ == "__main__":
    unittest.main()
