# XDownloader 项目上下文与设计规格

本文档用于在会话迁移后完整承接需求、技术选型、架构设计与工程约束。

---

## 1. 项目定位与已确认决策

- **项目名称**：`XDownloader`
- **项目路径**：`./`（Android / Flutter 跨平台工程，一期优先交付 Android 端，架构保持跨平台可扩展）
- **核心技术栈**：**Flutter（Dart）+ 少量 Android 原生 Kotlin 适配层（Platform Channel）**
- **依赖策略**：**接受引入成熟第三方依赖**（包含 FFmpeg 用于高质量 MP4 → GIF 转码及可能的 HLS 封装）
- **一期解析范围**：**免登录下载**（优先覆盖公开推文，架构上预留后续扩展登录态/NSFW 解析器的接口）
- **文件命名时间基准**：使用**下载时间**（格式 `yyyyMMdd_HHmmss`）；同时解析并保留**发推时间**（接口字段或 Snowflake ID 反推）供展示、日志或后续扩展使用

---

## 2. 功能需求规格（已确认 9 项）

### 2.1 剪贴板自动获取与粘贴入口
- 进入 App 时自动检测剪贴板，若包含有效 X 链接（`x.com`、`twitter.com`、`fxtwitter.com`、`t.co` 短链等），自动触发解析流程。
- 适配 **Android 10+ 剪贴板隐私限制**：仅在窗口真正获得焦点后（`AppLifecycleState.resumed` 延迟一帧或窗口获焦回调）读取剪贴板。
- **防重复触发**：记录上一次已自动处理的链接/推文 ID，避免反复切回 App 重复下载。
- 提供显式**粘贴按钮**：手动点击粘贴可强制读取并重新解析，不受自动去重限制。
- 与“自动下载最高画质”联动：开启时自动入队下载；关闭时弹出画质/媒体选择界面。

### 2.2 文件命名规范
- **视频命名示例**：`SERobinsonJr_1920p_20261207_144736.mp4`
  - 结构：`{username}_{quality}_{yyyyMMdd_HHmmss}.{ext}`
  - `username`：推文作者 handle（不含 `@`，如 `SERobinsonJr`）。
  - `quality`：视频清晰度档位（如 `1920p`、`1280p`、`852p`、`568p`，按分辨率统一口径计算）。
  - 时间戳：本地**下载时间**（`yyyyMMdd_HHmmss`）。
- **图片与 GIF 命名**：
  - 图片：`{username}_{width}x{height}_{yyyyMMdd_HHmmss}.{ext}`（或无分辨率时用 `orig`）。
  - GIF：`{username}_GIF_{yyyyMMdd_HHmmss}.gif`。
- **并发防重名**：同一秒内下载同一推文的多张图片/多个视频时，在扩展名前追加序号（如 `_1`、`_2`）。
- **发推时间获取（辅助数据）**：
  - 优先读取 API 返回的 `created_at` / `created_timestamp`；
  - 兜底使用 X Snowflake ID 反推：`(tweetId >> 22) + 1288834974657`。

### 2.3 画质选择、自动最高画质与大小显示
- 参考图：`./docs/assets/ref_quality_picker.jpg`
  - 顶部左侧“全部”全选按钮，右侧关闭按钮 `×`。
  - 中间 3 列圆角卡片网格，选中时显示勾选标识。
  - **去掉参考图底部的“书签/收藏”按钮**，仅保留“下载”主按钮（可附带“自动下载最高画质”快捷开关，同步配置页开关）。
  - **视频卡片下方清晰标识视频大小与清晰度**（以及播放图标，见 2.7）。
- **精确大小获取**：
  - X 接口仅返回变体 `url` 与 `bitrate`，不直接返回文件字节数。
  - 解析完成后，对各 MP4 变体并发发送 HTTP `HEAD` 请求读取 `Content-Length`，异步刷新卡片大小；若偶发无法获取，则以 `bitrate * duration / 8` 估算并加 `~` 前缀。

### 2.4 GIF 按 GIF 格式下载
- X 平台将所有 GIF 统一存为无声循环 MP4（`animated_gif`），不提供原生 `.gif` 直链。
- 下载流程：先下载 MP4 到临时文件，再通过 **FFmpeg**（`palettegen` + `paletteuse` 两遍/单条滤镜链）本地转码为真正的 `.gif` 文件后写入目标目录，并清理临时 MP4。
- 为避免 GIF 体积失控或内存峰值过高，默认设置合理的帧率上限（如 15–20 fps）与调色板参数（可在设置中调整）。

### 2.5 下载位置可指定
- **默认保存目录**：`Download/XDownloader`。
- **Android 10–15 合规适配**：
  - 默认目录通过 `MediaStore.Downloads`（`RELATIVE_PATH = Download/XDownloader`）写入，无需高风险存储权限，系统文件管理器与相册立即可见。
  - 自定义目录通过系统 **SAF（`ACTION_OPEN_DOCUMENT_TREE`）** 选择文件夹，使用 `takePersistableUriPermission` 持久化授权，通过 `DocumentFile` / `ContentResolver` 写入。

### 2.6 并发下载、失败重试与通道关闭
- 支持多任务**并发下载**（默认最大并发数 3，可在设置中配置）。
- Android 端使用**前台服务（`ForegroundService`）**保活并在通知栏展示总体下载进度，避免切到后台被系统终止。
- **重试与下载通道释放**：
  - 每次下载尝试绑定独立的 `CancelToken`、HTTP 响应流与文件输出流。
  - 发生超时、断流或服务端异常时，**必须立即取消并关闭原下载通道（`cancelToken.cancel()` + 关闭流与临时句柄）**，再按退避间隔（如 1s → 2s → 4s）发起下一次重试。
  - 累计失败 **3 次** 后标记任务状态为 `FAILED`，彻底关闭所有关联通道并清理残留临时文件（`.part`），支持用户后续手动点击重试或删除。

### 2.7 视频与图片混合下载及视频标识
- 支持单推文内的多图、多视频、GIF 混合下载（X 单条推文最多 4 个媒体）。
- **界面交互区分**：
  - **单视频推文**：卡片网格平铺该视频的全部清晰度档位（如 `1920p` / `1280p` / `852p` / `568p`），勾选后下载。
  - **多图 / 图+视频+GIF 混合推文**：卡片网格平铺推文中的每个媒体项；**视频卡片下方添加播放图标（▶）**以与图片明确区分，同时展示文件大小与当前所选清晰度（支持点击切换单个视频的清晰度）；GIF 卡片标注 `GIF`。

### 2.8 必要日志记录
- 本地滚动文件日志，存放于应用私有目录（如 `app_files/logs/`），按天或大小轮转（例如保留最近 7 天或上限 10 MB）。
- 关键记录节点：
  - 入口来源（剪贴板自动 / 手动粘贴 / X 分享）与原始文本
  - URL 规范化、短链展开结果与提取的 `tweetId`
  - L1 / L2 解析引擎耗时、HTTP 状态码与回退原因
  - `HEAD` 获取文件大小结果
  - 下载任务入队、并发槽位、失败异常堆栈、旧通道关闭确认、重试次数
  - FFmpeg GIF 转码参数与耗时
  - 最终文件写入路径与结果
- 严禁记录敏感凭据（为后续可能扩展的 Cookie 做脱敏过滤）。
- 设置页提供**日志查看**与**一键导出/分享日志**功能。

### 2.9 接入 X 分享并自动识别下载
- 参考图：`./docs/assets/ref_x_share_sheet.jpg`
- **实现方式**：
  - 在 `AndroidManifest.xml` 中注册 `Intent.ACTION_SEND`（`mimeType="text/plain"`），指向独立的透明主题 `ShareReceiverActivity`（`Theme.Translucent.NoTitleBar`）。
  - 收到分享文本后提取 X 链接：
    - 若已开启“自动下载最高画质”：直接提交后台下载服务并弹出轻提示（Toast + 通知栏进度），随即关闭透明 Activity，**不跳出 X 界面**。
    - 若未开启“自动下载最高画质”：以透明弹窗样式展示选画质/媒体界面，确认下载后关闭并返回 X。
- **已知平台限制**：
  - X 客户端底部横向快捷分享栏（Telegram / Discord / 信息等）的排序由 X App 内部控制，第三方应用无法强制插队到最前；通常排在右侧或需点击最左侧「**分享...**」打开 Android 系统分享面板（可在系统分享面板中长按将 `XDownloader` 置顶固定）。

---

## 3. X 媒体解析与下载技术架构

### 3.1 解析层：双引擎免登录回退（预留 L3 扩展点）

```text
推文链接 (x.com / twitter.com / t.co)
  │
  ▼  URL 规范化 / 短链 302 展开 → 提取 tweetId
  │
  ├─► [L1 首选] Syndication API
  │     GET https://cdn.syndication.twimg.com/tweet-result?id={id}&lang=en&token={token}
  │     token 计算：((Number(id) / 1e15) * Math.PI).toString(36).replace(/(0+|\.)/g, '')
  │     优点：官方嵌入式接口，免登录、极稳、响应快
  │
  ├─► [L2 回退] FxTwitter API（当 L1 失败、空媒体、被限流或字段缺失时）
  │     GET https://api.fxtwitter.com/status/{id}
  │     优点：结构化 JSON，补全部分多图/引用/受限公开推文
  │
  └─► [L3 预留接口] 未来按需扩展 WebView 登录态拦截（用于 NSFW / 年龄限制 / 锁推）
```

### 3.2 媒体直链提取规则
- **图片**：取 `pbs.twimg.com` 原链，改写查询参数为 `?format={ext}&name=orig` 获取最高分辨率原图。
- **视频**：从 `variants` 过滤 `content_type == "video/mp4"`，按 `bitrate` 降序排列作为可选清晰度列表；若推文仅存在 `application/x-mpegURL`（`.m3u8`），则走 FFmpeg HLS 下载封装兜底。
- **GIF**：识别 `type == "animated_gif"`，下载其 MP4 变体并走 FFmpeg 转码为 `.gif`。

---

## 4. Flutter 与 Android 原生边界划分

| 层级 | 技术 | 职责 |
| :--- | :--- | :--- |
| **共享业务与 UI 层（~80%）** | Flutter / Dart | 全部 UI（主页、画质/媒体选择弹窗、下载队列、设置页、日志页）、URL 解析、L1/L2 抓取、并发调度与 3 次重试、`CancelToken` 通道释放、命名生成、滚动日志 |
| **FFmpeg 转码层** | FFmpegKit（移动端）/ 进程调用（桌面端） | MP4 → GIF 转码、HLS 兜底封装 |
| **Android 原生适配层（~20%，Kotlin）** | Platform Channel + Native Components | 1. `ShareReceiverActivity`（透明分享入口）<br>2. `StorageChannel`（`MediaStore.Downloads` 默认目录 + SAF 自定义目录持久化写入）<br>3. `DownloadForegroundService`（切后台保活与通知栏总进度） |

### 建议工程目录结构

```text
XDownloader/
├── docs/
│   ├── PROJECT_CONTEXT.md          # 本文档
│   └── assets/
│       ├── ref_quality_picker.jpg  # 参考图1：画质选择弹窗
│       └── ref_x_share_sheet.jpg   # 参考图2：X 分享面板
├── lib/
│   ├── main.dart
│   ├── core/
│   │   ├── config/                 # 设置项持久化（自动最高画质、并发数、保存目录等）
│   │   ├── logger/                 # 滚动文件日志与导出
│   │   └── network/                # Dio 客户端封装（超时、代理、UA）
│   ├── data/
│   │   ├── models/                 # TweetInfo, MediaItem, VideoVariant, DownloadTask
│   │   ├── parsers/                # TweetParser 接口, SyndicationParser, FxTwitterParser, FallbackParser
│   │   └── platform/               # StorageChannel, ShareChannel, ForegroundServiceChannel
│   ├── domain/
│   │   ├── download_manager.dart   # 并发队列、3次退避重试、CancelToken 通道释放
│   │   ├── filename_builder.dart   # 命名规则与防重名处理
│   │   └── gif_converter.dart      # FFmpeg MP4→GIF 转码封装
│   └── presentation/
│       ├── home/                   # 主页（粘贴栏、下载队列、任务状态与重试）
│       ├── picker/                 # 画质与混合媒体选择弹窗（对齐参考图1）
│       ├── settings/               # 下载目录、自动最高画质、并发数、日志入口
│       └── logs/                   # 日志查看与导出页
└── android/
    └── app/src/main/kotlin/.../
        ├── MainActivity.kt
        ├── ShareReceiverActivity.kt
        ├── StorageChannelHandler.kt
        └── DownloadForegroundService.kt
```

---

## 5. 开发环境与工程约束

1. **Android 工具链复用**：若需检查、配置或安装 Android SDK / Flutter / NDK 等工具链，优先检查并复用于 `/work/Projects/Android/Toolchains`，操作前先阅读该目录内的文档。
2. **临时文件路径**：中间文件与脚本缓存避免写入 `/tmp/`，优先使用项目内 `./.tmp/` 或 `./build/tmp/`；App 运行期下载临时文件（`.part`、待转码 MP4）使用应用私有缓存目录并在任务结束或失败清理时删除。
3. **路径与日志规范**：脚本与配置优先使用相对路径；所有日志、提示、报错文案使用正式、清晰的产品化表述。

---

## 6. 建议的新会话实施路径

1. **环境检查与工程初始化**：检查 Flutter / Android 工具链（含 `/work/Projects/Android/Toolchains`），初始化 Flutter 工程与基础依赖（`dio`、状态管理、FFmpegKit 等）。
2. **解析层与单元测试**：实现 L1（Syndication）+ L2（FxTwitter）解析器、短链展开、`HEAD` 大小获取、命名生成器，并用真实推文链接验证单视频、多图、混合媒体、GIF 四类场景。
3. **下载引擎与日志系统**：实现并发队列、3 次退避重试与旧通道强制释放、FFmpeg GIF 转码、本地滚动文件日志。
4. **Android 原生适配层**：实现 `StorageChannel`（默认 `Download/XDownloader` + SAF 自定义目录）、`DownloadForegroundService`、`ShareReceiverActivity` 透明分享入口。
5. **UI 页面联调**：完成主页（自动剪贴板 + 粘贴按钮 + 任务列表）、画质/混合媒体选择弹窗（对齐参考图 1，去掉收藏，视频下方带播放图标与大小）、设置页与日志页。
6. **真机端到端验证**：验证冷启动剪贴板、X 分享自动下载、多图/视频混合并发、断网重试与通道释放、GIF 转码输出、自定义目录落盘。
