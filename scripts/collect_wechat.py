#!/usr/bin/env python3
"""iPhone 微信自动采集脚本（浅色模式 v1）。

通过 iPhone-use 现有 HTTP API（默认 http://127.0.0.1:7390）自动遍历微信会话：
前置检查 → 归位聊天列表 → OCR 识别会话行 → 屏蔽词过滤 → 进入会话 → 标题校验
→ 截原图 1125×2436 → 上滑继续（每会话最多 N 屏）→ 返回列表 → 下一个 → 报告。

约束：
- 仅使用 Python 标准库（urllib / json / zlib / hashlib 等）。
- 只做只读操作：截图、OCR、点击、滑动、回首页、启动微信。
  不点击输入框 / 语音视频通话 / 转账红包 / 删除等，不发送任何消息。
- v1 仅浅色模式：检测到深色背景直接报错停止，不产出截图。

用法：
    python3 scripts/collect_wechat.py --device <udid> --limit 30 \\
        --screens-per-chat 3 --out ../wechat-yolo-training/pool/raw
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Any

WECHAT_BUNDLE_ID = "com.tencent.xin"
DEFAULT_PORT = "7390"

# 会话屏蔽词（参考 MHXY ContactBlocklist.DefaultKeywords）
BLOCKLIST = (
    "公众号",
    "服务号",
    "订阅号",
    "小程序",
    "视频号",
    "收藏",
    "文件传输助手",
    "微信团队",
    "腾讯新闻",
)

# 深色模式判定：全图平均亮度（0-255）低于该阈值即为深色背景
DARK_MODE_LUMA_THRESHOLD = 100.0

# 聊天页输入栏提示（直接输入「发送消息」/ 按住说话 / 可按住 转文字 等模式）
CHAT_INPUT_HINTS = ("发送消息", "按住")
# 联系人资料页特征文字（避免把资料页误判成聊天页）
PROFILE_MARKERS = ("音视频通话", "备注和标签", "朋友权限", "设为星标朋友", "更多信息", "添加到通讯录")
# 聊天列表底部 tab 标签
TAB_COMMUNICATE = "通讯录"
TAB_DISCOVER = "发现"
TAB_ME = "我"
TAB_WECHAT = "微信"

SLEEP_SHORT = 0.6
SLEEP_STANDARD = 0.9
SLEEP_SCROLL = 0.9


class ApiError(RuntimeError):
    """HTTP API 调用失败。"""


class CollectError(RuntimeError):
    """采集流程无法继续。"""


@dataclass
class Capture:
    png: bytes
    ocr: dict[str, Any]
    width: int
    height: int
    screen_hash: str


@dataclass
class ChatRow:
    name: str
    summary: str
    x: int
    y: int


@dataclass
class RunStats:
    collected: int = 0
    duplicates: int = 0
    chats: list[dict[str, Any]] = field(default_factory=list)
    files: list[str] = field(default_factory=list)


# ---------------------------------------------------------------------------
# 纯函数：页面判定 / 会话行解析 / 屏蔽词 / PNG 亮度
# ---------------------------------------------------------------------------


def normalize_text(text: str) -> str:
    """去掉空白并全角转半角（仅用于比较）。"""
    return "".join(str(text or "").split())


def strip_ellipsis(text: str) -> str:
    """清理标题两侧的噪声：返回箭头（<）前缀、省略号后缀等。"""
    s = normalize_text(text)
    s = s.lstrip("<>＜‹〈")
    return s.rstrip("….·")


def _clean_title(text: str) -> str:
    # 标题可能被 OCR 截断成 "xxxx.."，或被并入 "< " 返回箭头 / "群名(5)" 人数后缀
    return strip_ellipsis(text)


def chat_dedupe_key(name: str) -> str:
    """会话名归一化 key：截掉列表里的截断省略号及其后噪声，避免 OCR 差异导致重复进入同一会话。"""
    s = normalize_text(name)
    for ell in ("…", "⋯", "..."):
        s = s.replace(ell, "..")
    idx = s.find("..")
    if idx >= 0:
        s = s[:idx]
    return s.rstrip(".·")


def chat_names_equivalent(a: str, b: str) -> bool:
    """两个列表会话名是否应视为同一会话（兼容截断省略号 OCR 抖动）。"""
    ka, kb = chat_dedupe_key(a), chat_dedupe_key(b)
    return bool(ka) and ka == kb


def is_blocked_contact(name: str, summary: str | None) -> str | None:
    """会话是否命中屏蔽词。

    规则参考 MHXY ContactBlocklist：Name 前缀匹配 + Summary 完全等于匹配。
    命中返回关键词，否则 None。
    """
    n = (name or "").strip().lower()
    s = (summary or "").strip().lower()
    for keyword in BLOCKLIST:
        kw = keyword.lower()
        if n.startswith(kw):
            return keyword
        if s and s == kw:
            return keyword
    return None


def _band_items(items: list[dict[str, Any]], height: int, top: float | None = None,
                bottom: float | None = None) -> list[dict[str, Any]]:
    out = []
    for item in items:
        y = item.get("y", 0)
        if top is not None and y < top * height:
            continue
        if bottom is not None and y > bottom * height:
            continue
        out.append(item)
    return out


def classify_page(items: list[dict[str, Any]], width: int, height: int) -> str:
    """根据 OCR 文本与坐标判定当前页面：chat_list / chat / other。"""
    if width <= 0 or height <= 0:
        return "other"
    bottom_texts = [normalize_text(i.get("text", "")) for i in _band_items(items, height, top=0.88)]
    joined_bottom = "".join(bottom_texts)

    has_tabs = (
        TAB_COMMUNICATE in joined_bottom
        and TAB_DISCOVER in joined_bottom
        and any(t == TAB_ME for t in bottom_texts)
    )
    if has_tabs:
        return "chat_list"

    has_input_hint = any(hint in joined_bottom for hint in CHAT_INPUT_HINTS)
    if has_input_hint and not any(marker in joined_bottom for marker in PROFILE_MARKERS):
        return "chat"
    return "other"


def _is_chrome_text(text: str) -> bool:
    """聊天列表顶部/底部的 UI 文字（搜索框、登录提示、折叠置顶等），不是会话行。"""
    t = normalize_text(text)
    if not t:
        return True
    if t == "搜索":
        return True
    return "已登录" in t or "折叠置顶聊天" in t


def parse_chat_rows(items: list[dict[str, Any]], width: int, height: int) -> list[ChatRow]:
    """从聊天列表 OCR 结果中解析会话行（昵称、摘要、点击坐标）。"""
    if width <= 0 or height <= 0:
        return []
    # 昵称/摘要在左中部；头像区（x 很小）的 OCR 文字与右侧时间列要排除
    content = []
    for item in _band_items(items, height, top=0.17, bottom=0.88):
        x = item.get("x", 0)
        if x < 0.22 * width or x > 0.66 * width:
            continue
        if _is_chrome_text(item.get("text", "")):
            continue
        content.append(item)
    if not content:
        return []

    # 按 y 聚类成行：同一行内的昵称/摘要间距远小于行间距
    content.sort(key=lambda i: (i.get("y", 0), i.get("x", 0)))
    clusters: list[list[dict[str, Any]]] = []
    gap_limit = 0.05 * height
    for item in content:
        if clusters and abs(item.get("y", 0) - clusters[-1][-1].get("y", 0)) <= gap_limit:
            clusters[-1].append(item)
        elif clusters and (item.get("y", 0) - clusters[-1][0].get("y", 0)) <= gap_limit:
            clusters[-1].append(item)
        else:
            clusters.append([item])

    rows: list[ChatRow] = []
    for cluster in clusters:
        left = [i for i in cluster if i.get("x", 0) < 0.62 * width]
        if not left:
            continue
        left.sort(key=lambda i: (i.get("y", 0), i.get("x", 0)))
        name_item = left[0]
        name = normalize_text(name_item.get("text", ""))
        if not name:
            continue
        summary = " ".join(normalize_text(i.get("text", "")) for i in left[1:])
        rows.append(ChatRow(
            name=name,
            summary=summary,
            x=int(name_item.get("x", 0)),
            y=int(name_item.get("y", 0)),
        ))
    return rows


def title_matches(items: list[dict[str, Any]], height: int, expected_name: str) -> bool:
    """顶部标题是否与期望会话名匹配（兼容截断省略号 / 返回箭头 / 群人数后缀）。"""
    expected = _clean_title(expected_name)
    if not expected:
        return False
    for item in items:
        if item.get("y", 0) > 0.15 * height:
            continue
        text = _clean_title(item.get("text", ""))
        if not text:
            continue
        if text == expected or text in expected or expected in text:
            return True
        # 截断标题：比较公共前缀
        limit = min(len(text), len(expected), 4)
        if limit >= 2 and text[:limit] == expected[:limit]:
            return True
    return False


def top_title_texts(items: list[dict[str, Any]], height: int) -> list[str]:
    """当前页面顶部区域文本（用于日志）。"""
    return [normalize_text(i.get("text", "")) for i in items if i.get("y", 0) <= 0.15 * height]


def is_group_fallback_title(items: list[dict[str, Any]], height: int) -> bool:
    """未命名群聊标题会显示为「群聊（N）」，此时无法用列表名匹配标题。"""
    return any("群聊" in text for text in top_title_texts(items, height))


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def png_average_luma(data: bytes) -> float | None:
    """计算 PNG 图片的平均亮度（0-255），用于判断是否深色模式。

    仅支持 8-bit 非隔行 PNG（灰度 / RGB / RGBA / 灰度+Alpha），
    其他格式返回 None。
    """
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return None
    pos = 8
    idat = bytearray()
    width = height = bit_depth = color_type = interlace = 0
    while pos + 8 <= len(data):
        length = int.from_bytes(data[pos:pos + 4], "big")
        ctype = data[pos + 4:pos + 8]
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width = int.from_bytes(chunk[0:4], "big")
            height = int.from_bytes(chunk[4:8], "big")
            bit_depth = chunk[8]
            color_type = chunk[9]
            interlace = chunk[12]
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    if width <= 0 or height <= 0 or bit_depth != 8 or interlace != 0:
        return None
    channels = {0: 1, 2: 3, 4: 2, 6: 4}.get(color_type)
    if channels is None:
        return None
    try:
        raw = zlib.decompress(bytes(idat))
    except zlib.error:
        return None
    stride = width * channels
    if len(raw) < height * (stride + 1):
        return None

    prev = bytearray(stride)
    total = 0.0
    count = 0
    p = 0
    for y in range(height):
        ftype = raw[p]
        p += 1
        line = bytearray(raw[p:p + stride])
        p += stride
        if ftype == 1:
            for i in range(channels, stride):
                line[i] = (line[i] + line[i - channels]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = line[i - channels] if i >= channels else 0
                b = prev[i]
                c = prev[i - channels] if i >= channels else 0
                line[i] = (line[i] + _paeth(a, b, c)) & 0xFF
        elif ftype != 0:
            return None
        if y % 8 == 0:
            step = channels * 8
            for i in range(0, stride - channels + 1, step):
                if channels >= 3:
                    r, g, bl = line[i], line[i + 1], line[i + 2]
                    total += 0.299 * r + 0.587 * g + 0.114 * bl
                else:
                    total += line[i]
                count += 1
        prev = line
    if count == 0:
        return None
    return total / count


# ---------------------------------------------------------------------------
# HTTP API 客户端
# ---------------------------------------------------------------------------


class Api:
    def __init__(self, base: str, timeout: float = 40.0) -> None:
        self.base = base.rstrip("/")
        self.timeout = timeout

    def _request(self, method: str, path: str, params: dict[str, Any] | None = None,
                 body: dict[str, Any] | None = None) -> tuple[bytes, dict[str, str]]:
        url = self.base + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        data = None
        headers = {"Accept": "*/*"}
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                return resp.read(), {k.lower(): v for k, v in resp.headers.items()}
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")[:500]
            raise ApiError(f"{method} {path} -> HTTP {exc.code}: {detail}") from exc
        except urllib.error.URLError as exc:
            raise ApiError(f"无法连接 iPhone-use HTTP API ({self.base}): {exc.reason}") from exc

    def get_json(self, path: str, params: dict[str, Any] | None = None) -> Any:
        raw, _ = self._request("GET", path, params=params)
        return json.loads(raw.decode("utf-8"))

    def post_json(self, path: str, body: dict[str, Any]) -> Any:
        raw, _ = self._request("POST", path, body=body)
        return json.loads(raw.decode("utf-8"))

    # --- 设备 ---

    def devices(self) -> list[dict[str, Any]]:
        data = self.get_json("/devices")
        return list(data.get("devices", []))

    # --- 画面与 OCR ---

    def capture(self, device: str) -> Capture:
        raw, headers = self._request(
            "GET", "/screenshot",
            params={"device": device, "format": "png", "ocr": "1"},
        )
        ocr: dict[str, Any] | None = None
        raw_ocr = headers.get("x-screen-ocr")
        if raw_ocr:
            try:
                ocr = json.loads(base64.b64decode(raw_ocr))
            except Exception:
                ocr = None
        if not isinstance(ocr, dict):
            ocr = self.get_json("/ocr", {"device": device})
        width = int(headers.get("x-screen-width") or ocr.get("width") or 0)
        height = int(headers.get("x-screen-height") or ocr.get("height") or 0)
        if width <= 0 or height <= 0:
            width = int(ocr.get("width") or 0)
            height = int(ocr.get("height") or 0)
        if width <= 0 or height <= 0:
            width, height = 1125, 2436
        return Capture(
            png=raw,
            ocr=ocr,
            width=width,
            height=height,
            screen_hash=str(ocr.get("screenHash", "")),
        )

    # --- 输入（只读安全动作）---

    def tap(self, device: str, x: float, y: float, hold: float = 0.08) -> None:
        self.post_json("/tap", {"device": device, "x": int(x), "y": int(y), "hold": hold})

    def swipe(self, device: str, points: list[tuple[float, float]], duration: float = 0.35) -> None:
        self.post_json("/swipe", {
            "device": device,
            "points": [{"x": int(x), "y": int(y)} for x, y in points],
            "duration": duration,
        })

    def home(self, device: str) -> None:
        self.post_json("/home", {"device": device})

    def foreground(self, device: str) -> dict[str, Any] | None:
        try:
            data = self.get_json("/get_foreground_app", {"device": device})
        except ApiError:
            return None
        return data if isinstance(data, dict) else None

    def launch_app(self, device: str, bundle_id: str) -> dict[str, Any] | None:
        try:
            data = self.post_json("/launch_app", {"device": device, "bundle_id": bundle_id})
        except ApiError:
            return None
        return data if isinstance(data, dict) else None


# ---------------------------------------------------------------------------
# 采集流程
# ---------------------------------------------------------------------------


class WeChatCollector:
    def __init__(self, api: Api, device: str, out_dir: Path, limit: int,
                 screens_per_chat: int, report_path: Path, verbose: bool = False,
                 max_list_scrolls: int = 30) -> None:
        self.api = api
        self.device = device
        self.out_dir = out_dir
        self.limit = limit
        self.screens_per_chat = screens_per_chat
        self.report_path = report_path
        self.verbose = verbose
        self.max_list_scrolls = max_list_scrolls
        self.stats = RunStats()
        self.seen_hashes: set[str] = set()
        self.processed: set[str] = set()
        self.run_ts = datetime.now().strftime("%Y%m%d-%H%M%S")
        self.seq = 0
        self._last_size = (1125, 2436)

    # --- 日志 ---

    def log(self, message: str) -> None:
        print(f"[collect] {message}", flush=True)

    def debug(self, message: str) -> None:
        if self.verbose:
            print(f"[collect:debug] {message}", flush=True)

    # --- 哈希去重 ---

    def _load_existing_hashes(self) -> None:
        self.out_dir.mkdir(parents=True, exist_ok=True)
        for path in sorted(self.out_dir.glob("*.png")):
            try:
                self.seen_hashes.add(hashlib.md5(path.read_bytes()).hexdigest())
            except OSError:
                continue
        self.log(f"输出目录已有 {len(self.seen_hashes)} 个去重哈希: {self.out_dir}")

    # --- 前置：确认微信在前台 ---

    def ensure_wechat_foreground(self) -> None:
        info = self.api.foreground(self.device)
        bundle = None
        if isinstance(info, dict):
            app = info.get("foreground_app")
            if isinstance(app, dict):
                bundle = app.get("bundle_id")
        if bundle == WECHAT_BUNDLE_ID:
            self.log("微信已在前台")
            return
        if bundle:
            self.log(f"前台 App 为 {bundle}，尝试启动微信")
        else:
            self.log("无法读取前台 App（可能缺少开发者服务），尝试启动微信")
        result = self.api.launch_app(self.device, WECHAT_BUNDLE_ID)
        if isinstance(result, dict) and result.get("ok") is False:
            self.log(f"启动微信失败: {result.get('error') or result}")
        time.sleep(1.6)

    # --- 页面操作 ---

    def _tap_bottom_tab(self, text: str, capture: Capture) -> bool:
        items = capture.ocr.get("items", [])
        for item in items:
            if item.get("y", 0) < 0.88 * capture.height:
                continue
            if normalize_text(item.get("text", "")) == text:
                self.api.tap(self.device, item.get("x", 0), item.get("y", 0))
                time.sleep(SLEEP_SHORT)
                return True
        return False

    def _tap_back_arrow(self, capture: Capture) -> None:
        """点击左上角返回箭头。

        OCR 可能把返回箭头与标题合并成一个文本（如 "＜ 群名称"），
        此时用该文本的 y 与左上角 x 推回箭头位置。
        """
        for item in capture.ocr.get("items", []):
            text = normalize_text(item.get("text", ""))
            if item.get("y", 0) > 0.15 * capture.height:
                continue
            if text in ("<", "‹", "〈", "＜"):
                self.api.tap(self.device, item.get("x", 0), item.get("y", 0))
                time.sleep(SLEEP_SHORT)
                return
            if text.startswith(("<", "＜", "‹", "〈")):
                self.api.tap(self.device, 0.06 * capture.width, item.get("y", 0))
                time.sleep(SLEEP_SHORT)
                return
        # 兜底：导航栏左上角返回位
        self.api.tap(self.device, 0.06 * capture.width, 0.09 * capture.height)
        time.sleep(SLEEP_SHORT)

    def ensure_chat_list(self) -> Capture:
        """把微信归位到聊天列表页并返回该次截图。"""
        attempts = 0
        relaunched = False
        while attempts < 10:
            try:
                capture = self.api.capture(self.device)
            except ApiError as exc:
                if attempts >= 2:
                    raise CollectError(f"无法获取画面: {exc}") from exc
                time.sleep(SLEEP_SHORT)
                attempts += 1
                continue
            self._last_size = (capture.width, capture.height)
            kind = classify_page(capture.ocr.get("items", []), capture.width, capture.height)
            self.debug(f"ensure_chat_list: 第 {attempts + 1} 次判定页面 = {kind}")
            if kind == "chat_list":
                return capture
            if kind == "chat":
                self._tap_back_arrow(capture)
            else:
                # 先尝试点底部「微信」tab（可离开 通讯录/发现/我 页），否则点左上角返回
                if not self._tap_bottom_tab(TAB_WECHAT, capture):
                    self._tap_back_arrow(capture)
            attempts += 1
            if attempts == 6 and not relaunched:
                self.log("多次尝试仍未回到聊天列表，回到主屏并重启微信")
                try:
                    self.api.home(self.device)
                except ApiError:
                    pass
                time.sleep(SLEEP_SHORT)
                self.api.launch_app(self.device, WECHAT_BUNDLE_ID)
                time.sleep(2.0)
                relaunched = True
        raise CollectError("无法归位到微信聊天列表（请确认微信已登录且停留在聊天界面附近）")

    # --- 深色模式检查 ---

    def check_light_mode(self, capture: Capture) -> None:
        luma = png_average_luma(capture.png)
        self.debug(f"页面平均亮度: {luma}")
        if luma is None:
            self.log("无法解析 PNG 亮度，跳过深色模式检查")
            return
        if luma < DARK_MODE_LUMA_THRESHOLD:
            raise CollectError(
                f"检测到深色模式（平均亮度 {luma:.1f} < {DARK_MODE_LUMA_THRESHOLD:.0f}），"
                "v1 仅支持浅色模式：请先把系统/微信切到浅色模式后重试"
            )

    # --- 截图保存 ---

    def _save_screenshot(self, png: bytes) -> str | None:
        """保存截图；哈希重复返回 None。"""
        digest = hashlib.md5(png).hexdigest()
        if digest in self.seen_hashes:
            self.stats.duplicates += 1
            return None
        self.seq += 1
        name = f"wx_{self.run_ts}_{self.seq:04d}.png"
        path = self.out_dir / name
        path.write_bytes(png)
        self.seen_hashes.add(digest)
        self.stats.files.append(name)
        self.stats.collected += 1
        return name

    # --- 单个会话采集 ---

    def _chat_content_key(self, capture: Capture) -> tuple:
        """聊天内容区 OCR 签名（排除状态栏/标题/输入栏），用于判断滑动是否真的翻页。"""
        height = capture.height or 1
        items = (capture.ocr or {}).get("items") or []
        key = []
        for it in items:
            y = it.get("y", 0)
            if 0.12 * height <= y <= 0.86 * height:
                key.append((str(it.get("text", "")), int(y // 20)))
        return tuple(key)

    def _collect_chat(self, chat_name: str, first_capture: Capture) -> int:
        """已在聊天页：截图 + 下滑多次查看更早消息。返回本轮新增张数。"""
        added = 0
        capture = first_capture
        last_key = None
        for screen_index in range(self.screens_per_chat):
            if self.stats.collected >= self.limit:
                break
            key = self._chat_content_key(capture)
            if last_key is not None and key == last_key:
                # 下滑后画面没有变化：已到顶（或会话不足一屏）
                self.debug(f"{chat_name} 滑动后画面无变化，停止翻页")
                break
            saved = self._save_screenshot(capture.png)
            if saved:
                added += 1
                self.debug(f"已保存 {saved} ({chat_name} 第 {screen_index + 1} 屏)")
            if self.stats.collected >= self.limit or screen_index + 1 >= self.screens_per_chat:
                break
            # 下滑一屏（手指向下拖，查看更早的消息；聊天页打开时已在最新消息处）
            self.api.swipe(
                self.device,
                [
                    (0.5 * capture.width, 0.38 * capture.height),
                    (0.5 * capture.width, 0.72 * capture.height),
                ],
                duration=0.35,
            )
            time.sleep(SLEEP_SCROLL)
            capture = self.api.capture(self.device)
            last_key = key
        return added

    # --- 主流程 ---

    def run(self) -> dict[str, Any]:
        self._last_size = (1125, 2436)
        started = datetime.now().isoformat(timespec="seconds")
        self._load_existing_hashes()
        self.ensure_wechat_foreground()
        self.log("确认微信在前台")

        list_capture = self.ensure_chat_list()
        self.log("已归位到聊天列表")
        self.check_light_mode(list_capture)
        self.log("浅色模式检查通过")

        list_scrolls = 0
        last_list_hash = ""
        consecutive_empty_scrolls = 0

        while self.stats.collected < self.limit:
            try:
                capture = self.api.capture(self.device)
            except ApiError as exc:
                self.log(f"获取画面失败: {exc}")
                break
            kind = classify_page(capture.ocr.get("items", []), capture.width, capture.height)
            if kind != "chat_list":
                self.log(f"当前不在聊天列表（{kind}），尝试归位")
                capture = self.ensure_chat_list()

            rows = parse_chat_rows(capture.ocr.get("items", []), capture.width, capture.height)
            self.debug(f"解析到 {len(rows)} 个会话行: {[r.name for r in rows]}")

            candidate: ChatRow | None = None
            for row in rows:
                if chat_dedupe_key(row.name) in self.processed:
                    continue
                blocked = is_blocked_contact(row.name, row.summary)
                if blocked:
                    self.processed.add(chat_dedupe_key(row.name))
                    self.stats.chats.append({
                        "name": row.name, "status": "skipped_blocked",
                        "reason": f"batchlist:{blocked}",
                    })
                    self.log(f"跳过屏蔽会话: {row.name}（命中「{blocked}」）")
                    continue
                candidate = row
                break

            if candidate is None:
                # 当前屏没有可采集的新会话 → 滚动列表
                if list_scrolls >= self.max_list_scrolls:
                    self.log("已达最大列表滚动次数，停止")
                    break
                self.api.swipe(
                    self.device,
                    [
                        (0.5 * capture.width, 0.72 * capture.height),
                        (0.5 * capture.width, 0.42 * capture.height),
                    ],
                    duration=0.4,
                )
                time.sleep(SLEEP_SCROLL)
                list_scrolls += 1
                next_capture = self.api.capture(self.device)
                new_hash = hashlib.md5(next_capture.png).hexdigest()
                if new_hash == last_list_hash:
                    consecutive_empty_scrolls += 1
                    if consecutive_empty_scrolls >= 2:
                        self.log("列表已滚到底，停止")
                        break
                else:
                    consecutive_empty_scrolls = 0
                last_list_hash = new_hash
                continue
            else:
                consecutive_empty_scrolls = 0

            last_list_hash = hashlib.md5(capture.png).hexdigest()
            self.processed.add(chat_dedupe_key(candidate.name))
            self.log(f"进入会话: {candidate.name}")

            # 点击该会话行
            self.api.tap(self.device, candidate.x, candidate.y)
            time.sleep(SLEEP_STANDARD)
            chat_capture = self.api.capture(self.device)
            # 等页面切换完成（有时过渡较慢，截到的还是 chat_list）
            deadline = time.time() + 3.0
            while time.time() < deadline:
                items = chat_capture.ocr.get("items", [])
                kind = classify_page(items, chat_capture.width, chat_capture.height)
                if kind != "chat_list":
                    break
                time.sleep(0.4)
                chat_capture = self.api.capture(self.device)
            items = chat_capture.ocr.get("items", [])
            chat_kind = classify_page(items, chat_capture.width, chat_capture.height)
            # 未命名群聊的标题是「群聊（N）」，无法与列表名匹配，作为例外放行
            title_ok = (
                title_matches(items, chat_capture.height, candidate.name)
                or is_group_fallback_title(items, chat_capture.height)
            )

            if chat_kind != "chat" or not title_ok:
                reason = f"page={chat_kind}, title_ok={title_ok}"
                self.log(f"进入会话失败（{reason}），返回聊天列表")
                self.stats.chats.append({
                    "name": candidate.name, "status": "failed", "reason": reason,
                })
                try:
                    self.ensure_chat_list()
                except CollectError as exc:
                    self.log(f"归位聊天列表失败: {exc}")
                    break
                continue

            added = self._collect_chat(candidate.name, chat_capture)
            self.stats.chats.append({
                "name": candidate.name, "status": "collected", "screens": added,
            })
            self.log(f"会话 {candidate.name} 采集 {added} 张，累计 {self.stats.collected}/{self.limit}")

            # 返回聊天列表
            try:
                self.ensure_chat_list()
            except CollectError as exc:
                self.log(f"返回聊天列表失败: {exc}")
                break

        # 收尾：保证停在聊天列表
        try:
            self.ensure_chat_list()
        except CollectError as exc:
            self.log(f"收尾归位聊天列表失败: {exc}")

        finished = datetime.now().isoformat(timespec="seconds")
        report = {
            "started_at": started,
            "finished_at": finished,
            "device": self.device,
            "out": str(self.out_dir),
            "limit": self.limit,
            "screens_per_chat": self.screens_per_chat,
            "collected": self.stats.collected,
            "duplicates": self.stats.duplicates,
            "files": self.stats.files,
            "chats": self.stats.chats,
        }
        self.report_path.parent.mkdir(parents=True, exist_ok=True)
        self.report_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        return report


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def pick_device(devices: list[dict[str, Any]], selector: str | None) -> dict[str, Any]:
    if not devices:
        raise CollectError("未发现已连接的 iPhone（/devices 为空）")
    if selector:
        key = selector.strip().lower()
        for device in devices:
            if str(device.get("id", "")).lower() == key:
                return device
        for device in devices:
            if str(device.get("name", "")).lower() == key:
                return device
        for device in devices:
            if str(device.get("id", "")).lower().startswith(key):
                return device
        raise CollectError(f"找不到设备: {selector}")
    if len(devices) == 1:
        return devices[0]
    ids = ", ".join(str(d.get("id")) for d in devices)
    raise CollectError(f"存在多台设备，请用 --device 指定 UDID: {ids}")


def default_out_dir() -> Path:
    repo_root = Path(__file__).resolve().parents[1]
    return repo_root.parent / "wechat-yolo-training" / "pool" / "raw"


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="iPhone 微信自动采集（浅色模式 v1）：遍历会话并保存 1125×2436 聊天截图",
    )
    parser.add_argument(
        "--api",
        default=f"http://127.0.0.1:{os.environ.get('IPHONE_USE_PORT', DEFAULT_PORT)}",
        help="iPhone-use HTTP API 地址（默认 127.0.0.1:7390 或 IPHONE_USE_PORT）",
    )
    parser.add_argument("--device", default=None, help="设备 UDID / 名称（单设备可省略）")
    parser.add_argument("--limit", type=int, default=30, help="单次运行最多采集张数（默认 30）")
    parser.add_argument("--screens-per-chat", type=int, default=3, help="每会话最多截几屏（默认 3）")
    parser.add_argument("--out", default=str(default_out_dir()), help="输出目录（默认 ../wechat-yolo-training/pool/raw）")
    parser.add_argument("--scope", choices=("all", "unread"), default="all", help="采集范围（默认 all；unread 预留）")
    parser.add_argument("--report", default=None, help="采集报告 JSON 路径")
    parser.add_argument("--max-list-scrolls", type=int, default=30, help="聊天列表最多滚动次数")
    parser.add_argument("--verbose", action="store_true", help="输出调试日志")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.scope == "unread":
        print("[collect] unread 采集范围尚未实现（预留），当前仅支持 --scope all", file=sys.stderr)
        return 2

    api = Api(args.api)
    try:
        devices = api.devices()
        device = pick_device(devices, args.device)
    except (ApiError, CollectError) as exc:
        print(f"[collect] {exc}", file=sys.stderr)
        return 1

    device_id = str(device.get("id", ""))
    out_dir = Path(args.out).expanduser()
    run_ts = datetime.now().strftime("%Y%m%d-%H%M%S")
    report_path = Path(args.report).expanduser() if args.report else (
        out_dir.parent / "collect_reports" / f"collect_{run_ts}.json"
    )

    collector = WeChatCollector(
        api=api,
        device=device_id,
        out_dir=out_dir,
        limit=max(1, args.limit),
        screens_per_chat=max(1, args.screens_per_chat),
        report_path=report_path,
        verbose=args.verbose,
        max_list_scrolls=max(1, args.max_list_scrolls),
    )
    print(f"[collect] 设备: {device.get('name')} ({device_id})")
    print(f"[collect] 输出: {out_dir}")
    print(f"[collect] 目标: {args.limit} 张 / 每会话 {args.screens_per_chat} 屏")
    try:
        report = collector.run()
    except CollectError as exc:
        print(f"[collect] 失败: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("\n[collect] 已中断", file=sys.stderr)
        try:
            collector.ensure_chat_list()
        except Exception:
            pass
        return 130

    print("")
    print(f"[collect] 完成：采集 {report['collected']} 张，去重跳过 {report['duplicates']} 张")
    print(f"[collect] 报告: {report_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
