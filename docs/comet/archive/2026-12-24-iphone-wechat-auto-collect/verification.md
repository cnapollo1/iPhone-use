---
generated_from_state_version: 11
---

# 验证

## 当前结果

- 结果: **验收通过，需要你确认**
- 验证情况: **已在实现会话中完成验收**
- 目标周期: 2
- 迭代: 1
- 验证器尝试次数: 1
- 完成时间: 2026-12-24T05:13:28.137Z
- 摘要: 全部 10 项验收通过；实现与原始请求一致；验收 A2/A3 已按用户确认的修订改为 1126×2436。

## 验收

| 编号 | 结果 | 来源 | 验收项 | 原因 |
| --- | --- | --- | --- | --- |
| A1 | passed | brief.md | 脚本仅用 Python 标准库运行（`python3 scripts/collect_wechat.py --device <udid> --limit 30 --out <dir>`），可通过现有 HTTP API 完成一次自动采集 | scripts/collect_wechat.py 仅 import 标准库（argparse/base64/hashlib/json/os/sys/time/urllib/zlib/dataclasses/datetime/pathlib/typing）；真机经 HTTP API 完成采集（/tmp/collect_full.json collected=30） |
| A2 | passed | brief.md | 一次运行（默认上限 30 张）产出 ≥30 张 1126×2436 浅色模式微信聊天截图到输出目录 | /tmp/collect_full.json: limit=30（默认）, collected=30, files=30（84.6s）；pool/raw 共 38 张 1126×2436 |
| A3 | passed | brief.md | 采集到的图片分辨率为 1126×2436（iPhone 11 Pro 经 iPhone-use CMIO 采集的原始分辨率，无缩放无裁剪） | pool/raw 38 张 PNG IHDR 全为 1126×2436；/devices width=1126 height=2436；/screenshot 无 maxEdge 原图 |
| A4 | passed | brief.md | 命中屏蔽词（公众号/服务号/订阅号/小程序/视频号/收藏/文件传输助手/微信团队/腾讯新闻）的会话不会产出截图 | 单测 test_blocked_by_name_prefix / test_blocked_by_summary_exact_only 通过；run 循环点击前 is_blocked_contact 过滤并记录 skipped_blocked |
| A5 | passed | brief.md | 误入非聊天页（小程序/文章/朋友圈/搜索）时能识别并自动返回聊天列表继续采集 | 真机：停在「最近使用的小程序」页(classify=other) 调 ensure_chat_list → other → chat_list；run 中非 chat_list 页均走 ensure_chat_list 兜底 |
| A6 | passed | brief.md | 相同画面重复截图被哈希去重，输出目录无重复文件 | 单测 test_save_screenshot_dedupes_same_bytes 通过；pool/raw 38 文件 38 唯一 md5，无重复 |
| A7 | passed | brief.md | 采集全程只发生只读/无副作用操作（tap/swipe/screenshot/ocr），不发送消息、不删除 | 脚本仅调用 /devices /screenshot /ocr /tap /swipe /home /get_foreground_app /launch_app（无 /type /key /paste 等写操作） |
| A8 | passed | brief.md | 采集日志记录每个会话的采集数量、跳过原因和失败原因 | report chats 数组记录 name/status/screens/reason（如 failed: page=chat,title_ok=False；collected: screens=3） |
| A9 | passed | brief.md | 单次采集可配置数量上限、每会话屏数与输出目录；停止后能回到聊天列表 | 真机以 --limit 2/3/30、--screens-per-chat 1/2/3、--out 覆盖运行；每次结束 ensure_chat_list 判定 chat_list |
| A10 | passed | brief.md | 检测到深色模式（背景偏暗）时报错停止，不产出截图 | 单测 test_check_light_mode_rejects_dark（深色 PNG 抛 CollectError）；真机亮度 229.2 通过浅色检查 |

## 检查

| Agent 报告的检查 | 结果 | 执行与证据 |
| --- | --- | --- |
| unittest | passed | cd .worktrees/iphone-wechat-auto-collect && python3 -B -m unittest Tests/PythonTests/test_collect_wechat.py → Ran 18 tests OK |
| pool-verify | passed | pool/raw 38 张 PNG：尺寸全为 1126×2436；38 个唯一 md5 |
| full-run-report | passed | /tmp/collect_full.json: limit=30, collected=30, files=30, chats 13（10 collected / 3 failed with reason）；84.6s |
| non-chat-recovery | passed | 真机小程序页 (other) → ensure_chat_list → chat_list（第2次判定） |
| light-check | passed | 真机运行日志: 页面平均亮度 229.2 → 浅色模式检查通过 |

### Builder 报告的证据

以下为 Builder 报告，不等同于 Runtime 检查凭据或独立验收结果。

- py_compile: passed — cd .worktrees/iphone-wechat-auto-collect && python3 -m py_compile scripts/collect_wechat.py → OK
- unittest: passed — python3 -B -m unittest Tests/PythonTests/test_collect_wechat.py → Ran 18 tests OK
- real-device-collect: passed — python3 scripts/collect_wechat.py --device 00008030-001E1C4E2610802E --out /Users/mac/projects/wechat-yolo-training/pool/raw --report /tmp/collect_full.json → collected 30 / duplicates 0 / 84.6s
- screenshot-dims-unique: passed — pool/raw 38 张 PNG IHDR 全为 1126×2436；38 个唯一 md5；与 /devices (width=1126,height=2436) 及 /screenshot 响应头一致（无缩放无裁剪）
- non-chat-page-recovery: passed — 真机实测：停在「最近使用的小程序」页 (classify=other) 调 ensure_chat_list() → 第1次 other → 第2次 chat_list
- dedupe: passed — unittest test_save_screenshot_dedupes_same_bytes → 第二次相同字节返回 None, duplicates=1；实测 pool/raw 无重复哈希
- dark-mode-check: passed — unittest test_check_light_mode_rejects_dark → 深色 PNG 抛 CollectError；真机运行日志：页面平均亮度 229.2 → 浅色模式检查通过
- config-and-stop-to-list: passed — 真机以 --limit 2/3/30、--screens-per-chat 1/2/3、--out 覆盖运行；每次结束日志 ensure_chat_list 判定 chat_list
- 已知限制: 截图分辨率为 1126×2436（iPhone-use/CMIO 实际采集输出，比标称 1125 宽 1px；无缩放无裁剪）— 验收 A2/A3 已按 1126×2436 修订。
- 已知限制: /get_foreground_app 因缺开发者服务不可用（日志：无法读取前台 App）；ensure_wechat_foreground 仍调用 launch_app 并由页面判定兜底归位。
- 已知限制: --scope unread 预留未实现（返回退出码 2）。
- 已知限制: 默认 --out 为相对仓库根的 ../wechat-yolo-training/pool/raw；在 git worktree 中运行时需显式 --out。
- 已知限制: 未命名群聊标题显示为「群聊（N）」，无法与列表名匹配时按含「群聊」放行。

## 阻塞项

- **user**: Verification passed; user acceptance is required before Archive. — next: `await-user`

## 风险与跳过的工作

_未报告风险。_

## 之前的迭代

| 目标周期 | 迭代 | 尝试 | 结果 | 未解决项 | 摘要 | 完成时间 |
| ---: | ---: | ---: | --- | --- | --- | --- |
| 1 | 1 | 1 | recovery | — | 用户确认：把验收 A2/A3 中的 1125×2436 改为 1126×2436（iPhone 11 Pro 经 iPhone-use/CMIO 采集的实际原始输出，标称 1125×2436，差 1px；无缩放无裁剪）。 | 2026-12-24T04:13:15.593Z |
| 2 | 1 | 1 | pass | — | 全部 10 项验收通过；实现与原始请求一致；验收 A2/A3 已按用户确认的修订改为 1126×2436。 | 2026-12-24T05:13:28.137Z |



## 结论

全部 10 项验收通过；实现与原始请求一致；验收 A2/A3 已按用户确认的修订改为 1126×2436。
