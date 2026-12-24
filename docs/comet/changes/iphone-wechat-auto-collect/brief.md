# 目标

在 iPhone-use 新增「iPhone 微信自动采集」脚本：通过 iPhone-use 现有 HTTP API 自动遍历微信会话、进入聊天页、原分辨率截取 iPhone 11 Pro（iPhone-use/CMIO 采集输出 1126×2436；标称 1125×2436）浅色模式微信聊天截图并落盘到 `wechat-yolo-training/pool/raw/`（哈希去重），为后续 YOLO 迭代训练提供真实截图数据。

参考 MHXY 的微信自动采集逻辑：`UnreadChatCollector.cs`（遍历会话 → 进聊天 → 滚动 → 截屏 → 返回）、`ContactBlocklist.cs`（排除词）、`CollectScopeMode.cs`（采集范围）、`WeChatHomeNavigator.cs` / `SecondaryPageClassifier.cs` / `ForegroundApp.cs` / `TopBarTitleExtractor.cs`（页面识别、防误入小程序/文章页、首页导航、标题校验）。

# 范围

## 采集方式（最简）

- 新增 Python 脚本 `scripts/collect_wechat.py`（仅 Python 标准库，无第三方依赖），调用 iPhone-use 现有 HTTP API（默认 `http://127.0.0.1:7390`，`IPHONE_USE_PORT` 可改）：
  - `GET /devices` 选设备
  - `GET /screenshot`（不带 maxEdge → 1126×2436 原图，响应头有 X-Screen-Width/Height）
  - `GET /ocr` → 文本 + 坐标（页面识别、会话行解析）
  - `POST /tap`、`/swipe`、`/home`、`/launch_app`、`/get_foreground_app`、`/act`
- **不改 Swift 代码**、**不新增 HTTP 端点**、**不做 MCP tool**（当前只是采集，无 Agent 调用需求）
- 启动示例：`python3 scripts/collect_wechat.py --device <udid> --limit 30 --screens-per-chat 3 --out ../wechat-yolo-training/pool/raw`

## 采集流程

- 前置检查：设备在线、已解锁、微信在前台（不在则 `/launch_app` 拉起）、系统为浅色（检测到深色背景则报错停止）
- 归位到聊天列表（从任意状态恢复：必要时 `/home` 后重开微信 / 逐级返回 / 点底部「微信」tab）
- 识别聊天列表中的会话行（昵称、摘要、点击点）并按采集范围筛选（默认 `scope=all` 遍历全部会话；预留 `unread` 只采未读）
- 命中屏蔽词的会话跳过；其余进入会话
- 进入聊天页后截原图 1126×2436（不缩放、不裁剪），滚动继续截，直到达到每会话上限或无新内容
- 返回聊天列表继续下一个会话；必要时滚动列表寻找更多会话
- 输出采集报告/日志：进入的会话、跳过原因、失败原因、采集数量

## 排除

- **会话屏蔽词**（参考 MHXY `ContactBlocklist`；Name 前缀匹配 + Summary 完全匹配）：公众号、服务号、订阅号、小程序、视频号、收藏、文件传输助手、微信团队、腾讯新闻
- **非聊天页**（小程序 / 文章 / 朋友圈 / 搜索 / 视频号 等）：识别后自动返回聊天列表并继续
- 会话名称为空 / 无法识别：跳过

## 落盘与去重

- 输出目录默认 `../wechat-yolo-training/pool/raw/`（相对 iPhone-use 仓库根；可配）
- 原分辨率 1126×2436 图片落盘；文件命名带时间/序号避免覆盖
- 内容哈希去重（md5 或等效）：与输出目录已有图重复则跳过
- 单次运行数量上限（默认 30）与每会话屏数（默认 3）可配

## 模式（v1 仅浅色）

- **只采浅色模式**；不自动切换系统深色
- 深色模式留待浅色方案稳定后的后续迭代（不在本次验收）

## 安全约束

- 只做点击 / 滑动 / 截图 / OCR（只读）；绝不发送消息、删除或修改聊天内容、点开不可逆操作
- 不点击输入框、不点语音/视频通话、不点转账/红包等
- 异常页面（朋友圈/小程序/文章页/搜索）自动返回，不深入
- 页面无法识别或连续返回无效 → 停止并报告，不盲点

## 目录结构

### 新建
- `scripts/collect_wechat.py` — 采集脚本（屏蔽词、页面识别、会话行解析、采集编排、落盘去重、日志报告）

### 修改
- （无；仅当现有 HTTP API 存在能力缺口时才做最小必要修补）

### 明确不建
- 不新增 HTTP 端点、不做 MCP tool、不改 `wechat-yolo-training` 代码
- 不做预标 / 标注 / 训练

# 非目标

- 不做训练 / 预标 / 标注（属 wechat-yolo-training）
- 不做消息内容 OCR 入库 / 聊天记录数据库
- 不做深色模式采集（后续迭代）
- 不做多设备并发采集（v1 单设备按 UDID）
- 不主动发消息、不改微信设置/联系人、不删除任何数据
- 不做 MCP tool / 不新增 Swift 接口

# 验收示例

- 脚本仅用 Python 标准库运行（`python3 scripts/collect_wechat.py --device <udid> --limit 30 --out <dir>`），可通过现有 HTTP API 完成一次自动采集
- 一次运行（默认上限 30 张）产出 ≥30 张 1126×2436 浅色模式微信聊天截图到输出目录
- 采集到的图片分辨率为 1126×2436（iPhone 11 Pro 经 iPhone-use CMIO 采集的原始分辨率，无缩放无裁剪）
- 命中屏蔽词（公众号/服务号/订阅号/小程序/视频号/收藏/文件传输助手/微信团队/腾讯新闻）的会话不会产出截图
- 误入非聊天页（小程序/文章/朋友圈/搜索）时能识别并自动返回聊天列表继续采集
- 相同画面重复截图被哈希去重，输出目录无重复文件
- 采集全程只发生只读/无副作用操作（tap/swipe/screenshot/ocr），不发送消息、不删除
- 采集日志记录每个会话的采集数量、跳过原因和失败原因
- 单次采集可配置数量上限、每会话屏数与输出目录；停止后能回到聊天列表
- 检测到深色模式（背景偏暗）时报错停止，不产出截图

# Open questions

（无）

# 已确定

- Q1（采集方式）：**Python 脚本 `scripts/collect_wechat.py` 调用 iPhone-use 现有 HTTP API**；零 Swift 改动、无新端点、无 MCP
- Q2（采集范围）：默认 `scope=all`（遍历聊天列表全部会话，套屏蔽词）；预留 `unread` 模式
- Q3（数量）：单次默认上限 **30 张**、每会话最多 **3 屏**，均可配
- Q4（深/浅色）：**v1 仅浅色**，不自动切换；深色后续迭代