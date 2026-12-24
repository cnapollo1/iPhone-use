# 目标

基于 iPhone 11 Pro (1125×2436) 微信聊天界面截图，训练 YOLOv8s 气泡检测模型（30 类，含 `_self` 发送方变体）并集成 WeChatOCR 文本识别引擎，构建端到端的微信消息结构化提取管道：实时截图 → 裁剪聊天区 → YOLO 检测气泡/姓名/引用/表情等 → WeChatOCR 识别文本 → 输出结构化消息列表。

**核心定位**：iPhone-use 作为**数据采集与验证平台**，利用其成熟的 USB 投屏（CMIO + CoreDevice）、多设备管理、MCP 接入能力，采集高质量训练数据并在真机上验证推理管道。

# 范围

## 1. 数据采集（基于 iPhone-use 现有能力）

- 利用 iPhone-use 的 `ScreenCaptureManager` + `USBValeriaConfigurator` 实现稳定的 1125×2436 无损采集
- 覆盖深色/浅色模式、单聊/群聊、各类消息类型：文本、图片、语音、视频、文件、引用、表情/贴纸、名片、小程序、转账、红包、位置、合并转发、视频号、公众号文章等
- 采集 ≥500 张高质量实拍图，稀有类（转账、红包、位置、名片、合并转发）以合成增强补足
- 原始分辨率 1125×2436 保存，不裁剪，标注坐标基于原图
- 利用 iPhone-use 的 `MCPServer` 让 AI Agent 自动化采集多样化场景（滑动、切换聊天、切换主题、长按复制等）

## 2. 预标注与人工复核

- 复用现有 `prelabel_combined.py`（best.onnx YOLO + msg_rec.pt 分类器）自动生成初标
- 高置信度（≥0.7）框自动通过，低置信度导入 CVAT/LabelStudio 人工复核
- 确保 30 类标注一致性：22 个消息类（含 11 个 `_self` 变体）+ 8 个非消息丢弃类
- 利用 iPhone-use 的 `ScreenOCR` (Vision) 做快速文本预检，辅助人工复核

## 3. 模型训练（独立 Python 环境，复用 MHXY 经验）

- 架构：YOLOv8s + P2 头（保留浅层特征，适配小目标气泡）+ Focal Loss（处理类别不平衡）
- 训练策略：全图训练（不裁剪），原分辨率标注，框架自动 letterbox 到 imgsz
- 双分辨率导出：640（速度优先）+ 896（精度优先）ONNX，运行时按场景选择
- 数据增强：Mosaic、MixUp、CopyPaste（稀有类）、HSV、随机透视、字母盒保持宽高比
- 迭代训练支持：resume、冻结 backbone 微调、课程学习（简单→复杂场景）

## 4. OCR 集成

- WeChatOCR（macOS 社区版 @ztools-center/wechat-ocr-native）作为可选 OCR 引擎
- 复用 MHXY 中已验证的 P/Invoke 桥接：`libwcocr_wrapper.dylib` + `libwxocr.dylib` + `libmmmojo.dylib` + 模型文件
- 替代 Apple Vision / PaddleOCR，仅做文本识别，不替代 YOLO 检测器
- 支持中/英/数字混排、竖排文本、标点符号

## 5. 部署验证（集成到 iPhone-use）

- 在 iPhone-use 中新增 `WeChatMessageExtractor` 模块：截图 → 裁剪聊天区（适配 1125×2436） → YOLO 推理 → OCR 识别 → 结构化消息列表
- 通过 MCP Tool 暴露：`extract_wechat_messages(device_udid)` 供 AI Agent 调用
- 端到端延迟 ≤200ms/帧（含采集、预处理、推理、后处理）
- 输出格式：`[{type, sender, text, bbox, confidence, timestamp}]`

## 目录结构

### 新建
- `iPhone-use/Models/WeChat/` - YOLO ONNX 模型（best_640.onnx, best_896.onnx）及类别映射 JSON
- `iPhone-use/Sources/iPhoneUse/WeChat/` - Swift 侧推理桥接（ONNX Runtime C API / CoreML）
  - `WeChatYoloDetector.swift` - YOLO 推理封装
  - `WeChatOcrEngine.swift` - WeChatOCR 桥接
  - `WeChatMessageExtractor.swift` - 端到端管道
  - `ChatRegionCrop.swift` - 1125×2436 裁剪常量
- `iPhone-use/Resources/WeChatOCR/` - WeChatOCR 原生库与模型文件
- `iPhone-use/Data/WeChatTraining/` - 训练数据、标注、预标注脚本
- `docs/comet/changes/iphone-wechat-training/specs/` - 详细规格文档

### 修改
- `iPhone-use/Sources/iPhoneUse/Capture/ScreenCapture.swift` - 确保 1125×2436 采集无损，暴露原始 BGRA 帧给推理管道
- `iPhone-use/Sources/iPhoneUse/Capture/ScreenOCR.swift` - 新增 WeChatOCR 引擎选项（可选）
- `iPhone-use/Sources/iPhoneUse/MCP/MCPTools.swift` - 新增 `extract_wechat_messages` MCP Tool
- `iPhone-use/Sources/iPhoneUse/API/ControlAPI.swift` - HTTP API 暴露消息提取端点
- `iPhone-use/Package.swift` - 新增 ONNX Runtime / WeChatOCR 依赖

## 非目标

- 微信协议逆向、Hook、注入、Frida 等非视觉方案
- 表情包/贴纸语义理解（仅检测为 `emoji` 类，不做内容分类）
- 多设备并发训练数据采集（先单机验证，iPhone-use 已支持多设备但采集脚本先单机）
- 微信版本升级后的自动适配（需人工确认 UI 变化）
- 语音转文字（语音消息仅检测气泡，不做 ASR）
- 训练代码本身（在独立 Python 仓库完成，本 change 只负责集成部署）

## 验收示例

- 采集 ≥500 张高质量实拍图（含稀有类合成增强），覆盖深/浅色模式、单聊/群聊、30 类全部消息类型
- 预标注高置信度（≥0.7）自动通过率 ≥75%，人工复核后模型在验证集上 mAP@0.5 ≥0.85
- 导出 ONNX 模型在 iPhone 11 Pro 分辨率 (1125×2436 letterbox 到 896) 下推理 ≤50ms (ONNX Runtime CPU) 或 ≤30ms (CoreML/ANE)
- WeChatOCR 集成验证：中文识别准确率 ≥95%（测试集 100 条微信聊天文本）
- 端到端管道：截图 → 结构化消息列表，延迟 ≤200ms/帧，输出包含 type/sender/text/bbox/confidence/timestamp
- 双模型导出验证：best_640.onnx 推理速度 ≥ best_896.onnx 1.3 倍，best_896.onnx mAP@0.5 ≥ best_640.onnx +0.02
- ChatRegionCrop 常量适配 1125×2436：RefTop/RefBottom/Left/Right 正确裁剪聊天区，无黑边/截断
- 稀有类（转账、红包、位置、名片、合并转发）召回率 ≥0.80
- `_self` 变体分类准确率 ≥0.90（位置判断 + 类别一致性）
- MCP Tool `extract_wechat_messages` 可被 AI Agent 调用，返回结构化消息列表

# 关键决策

- **全图训练（不裁剪）**：原分辨率标注，框架自动 letterbox 缩放到 imgsz，避免边界召回损失和坐标映射 Bug
- **30 类粒度**：22 消息类（含 11 个 `_self` 发送方变体）+ 8 非消息丢弃类；`_self` 变体提供独立信号，补充位置判断，冲突时以位置为准
- **双模型导出**：640（速度优先，实时场景）+ 896（精度优先，离线/高质量场景），运行时动态选择
- **WeChatOCR 定位**：仅替代 Vision/PaddleOCR 做文本识别，不替代 YOLO 检测器；两者互补
- **数据来源**：iPhone-use 实时 USB 采集为主，辅以合成增强；不依赖公开数据集（分辨率/分布不匹配）
- **迭代训练**：支持 resume、freeze backbone + 低 lr 微调、课程学习（纯文本→混合→稀有类密集）
- **部署在 iPhone-use**：复用现有 CMIO 采集管道、MCP 接入、多设备管理，不重复造轮子
- **Swift 侧推理**：优先 CoreML（ANE 加速），回退 ONNX Runtime C API；模型文件打包在 App Bundle