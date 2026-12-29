# Blood 能否支撑 Pinshot？

2026-12-29 · P4 源码调研 · 已归档 · 结论适用于 [Blood v0.0.26](https://github.com/anomalyco/blood/releases/tag/v0.0.26)

**建议进入小规模原生验证。** 先用 Blood 写一个能贴测试图的窗口，验证「刚贴完直接 ⌘C，切回编辑器正常复制」和多窗口内存。两项都符合预期后，再接系统截图。这样可以在授予屏幕录制权限之前判断 Blood 是否适合日常使用。

## 技术基线

[Blood](https://github.com/anomalyco/blood/blob/v0.0.26/README.md) 是编译到原生代码和 WebAssembly 的通用语言。它用编译期所有权检查管理内存，支持通过 service 替换测试依赖。桌面 UI 是同仓库的可选库，macOS 后端使用 AppKit 和 Metal。Pinshot 可以直接构建原生程序，无需把 HTML 原型装进应用。

官方仍标记为早期 pre-alpha，1.0 前不保证向后兼容，所有权检查也有已知缺口。版本升级应单独验证，尤其要复测跨语言的图像释放、窗口焦点和输入法。

| 核对项 | 结果 |
| --- | --- |
| 官方发布 | 调研时 latest 为 v0.0.26，标签对应提交 `5e39bf1df33b6f948a10ad29dc8060682bf0233d`。下文均按该版本核对 |
| 构建条件 | 官方列出 Apple Silicon、macOS 15+，UI 要求 Xcode Command Line Tools 16.3+ |
| 当前机器 | arm64，macOS 27.3.1，Xcode 27.3，Apple Clang 21.0.0。已核对 SDK 头文件，PATH 和默认安装目录均未找到 Blood |
| P5 候选工具链 | 从发布页取 `blood-0.0.26-macos-arm64.tar.gz`，核对 GitHub 发布元数据中的 SHA-256 `d057a989731a975d68da322a5cee546b72dff5a0553ae9a7df0bf3cdbe2bf028`，隔离安装并固定项目版本 |

本轮只查文档、源码、发布元数据和本机环境。尚未下载或校验发行包、编译、签名或运行应用。P5 先按官方流程在临时目录执行 `blood new hello`，进入生成目录后验证 `blood check`、`blood test`、`blood run`，再记录 Pinshot 实际构建和打包命令。命令行样例成功还需另测 .app。

## 哪些能力已有依据

| 需求 | v0.0.26 证据 | 对 Pinshot 的影响 |
| --- | --- | --- |
| 多张无边框贴图 | [窗口声明](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/app/spec.blood#L73-L105) 支持动态位置、尺寸、可见性和关闭策略。[macOS 实现](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/mac/shell_mac.m#L2775-L2796) 配置浮动层级、跨桌面和全屏辅助行为 | 首测 FloatingPanel。关闭时显式移除窗口并释放图像，默认 Hide 可能留下资源。全屏覆盖效果要实测 |
| 立即复制与文字输入 | [显示窗口](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/mac/shell_mac.m#L2934-L2949) 时，非激活面板也会请求成为键盘目标。[OverlayHud 被设为 no_key](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/mac/shell_mac.m#L2688-L2693) | 贴图和需要输入的编辑层首选可接键的面板。只用 HUD 会影响 ⌘C、Esc 和中文输入 |
| 图像显示、标注 | [Runner.with_window](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/app/runner.blood#L797-L814) 可访问窗口。[图像接口](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/window/shell.blood#L860-L882) 支持上传、替换和释放 RGBA。[画布](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/canvas.blood#L320) 有线段绘制，[文本后端](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/mac/shell_mac.m#L1824) 有输入法组合文本处理 | 可以验证选区和预览。仍需解决原像素离屏合成、中文字形位置和候选词回车优先级 |
| 剪贴板与保存 | [ui.desktop](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/desktop/README.md) 提供文件对话框和 PNG 读写。[macOS 读取](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/desktop/mac/desktop_mac.m#L1575-L1616) 优先 PNG，再尝试 TIFF 转 PNG。[PNG 上限](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/desktop/desktop.blood#L20) 为 64 MiB | 测聊天、浏览器、纯文本及损坏图片。编码字节限制之外，解码前还要校验像素尺寸 |
| 系统截图 | 本轮未在 UI 包找到满足需求的屏幕捕获封装。[FFI 指南](https://github.com/anomalyco/blood/blob/v0.0.26/docs/guide/ffi.md) 支持声明框架与本地源码，[官方 UI 包](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/package.blood) 已采用 Objective-C | 试用小型 Objective-C 桥接，调用 Apple [SCScreenshotManager](https://developer.apple.com/documentation/screencapturekit/scscreenshotmanager) 获取单帧，用 [SCContentFilter](https://developer.apple.com/documentation/screencapturekit/sccontentfilter) 排除本应用窗口。已核对 SDK 声明，尚未跑通 |
| 快捷键和重复启动 | [UI 文档](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/README.md) 描述窗口内按键。本轮未确认系统级热键及运行中实例接收新命令的现成方案 | 分开验证全局注册、冲突回退和应用间命令送达。避免全局拦截 ⌘C |

## 三个决定是否继续的实验

1. **旧贴图会不会抢走 ⌘C？** 先贴 A、B，再截 C。重新显示 A、B 时可能分别触发 `makeKeyWindow`。分别测置顶 C、直接复制、取消三种结局。只有第一种应把键盘交给 C。若恢复旧窗抢焦点，先验证无焦点恢复的原生接口，再决定是否更换窗口实现。
2. **空闲和多贴图到底占多少内存？** [创建窗口时会初始化 Metal 渲染器](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/mac/shell_mac.m#L2882)。一份 3840 × 2160 RGBA8 裸像素约 31.6 MiB，三份约 94.9 MiB，另有纹理和渲染资源。这只是容量估算。对照空进程、无窗监听、空面板、同尺寸图片 1 张和 3 张、关闭十轮后的内存占用与 CPU。若空面板增量很高，比较原生轻量贴图窗口再决定。
3. **出错时剪贴板会怎样？** [系统写入路径](https://github.com/anomalyco/blood/blob/v0.0.26/pkg/ui/desktop/mac/desktop_mac.m#L1654-L1655) 先清空再写入，第二步失败可能已丢失原内容。置顶、取消、权限拒绝和编码失败都必须在调用写入前结束。对系统写入失败单独注入故障，保留图片供重试并明确提示，不能承诺原子回滚。

具体接口和验证顺序见[架构提案](architecture.md)。若需要长期维护 Blood 分支、大面积替换桌面库或内存与现有工具相近，先给出对照数据再决定投入。
