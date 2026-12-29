# Pinshot 原生架构提案

2026-12-29 · P4 提案（已归档，代码落位曾随 P5–P8 更新，当前结构以 [README](../../README.md) 与源码为准） · 基于 [Blood v0.0.26 源码调研](technical-research.md)

建议用一个 Pinshot.app 进程运行 Blood 事件循环。Blood 管理工作流、选区、标注、贴图和设置。优先复用 ui.app 与 ui.desktop，先把 Objective-C 限定在系统截图等确有缺口的接口。Tinycast 只发命令，不传图像，也不持有窗口。以下类型名表达职责，具体签名以原生验证为准。

## 两条数据路径

- **截图**　入口发出 Capture → 记录并隐藏旧贴图 → 获取屏幕静帧 → 在静帧上框选和标注 → 按选区原始像素合成 → 复制或新建贴图 → 释放整屏数据。所有退出路径恢复仍存活的旧贴图，置顶时最后让新图接收键盘。
- **剪贴板贴图**　入口发出 PinClipboard → 主动读取一次图片 → 校验并解码 → 在当前屏幕居中贴图。无图或图片无效时提示并结束。此路径无需屏幕捕获权限。

系统交互截图可用作耗时和图像质量对照。主方案取单帧后自绘选区，因为松手后用户仍要扩大范围、移动选区和原位画框，仅保留已裁好的图片无法找回边缘外的内容。

## 模块边界与并行分工

| 负责人 | 模块 | 输入和输出 |
| --- | --- | --- |
| Codex | 应用协调、公共类型、构建与签名 | 串行接收命令和异步结果，分配请求 ID，决定焦点、清理和退出时机 |
| Pi 01 | 捕获与选区 | 请求 ID、屏幕标识、排除窗口 → 静帧与坐标映射，或取消、拒绝、失败。负责 ScreenCaptureKit 桥接 |
| Pi 02 | 编辑与合成 | 静帧、选区、标注序列 → 预览和不可变成图。负责工具栏、样式、输入法、撤销重做 |
| Pi 03 | 贴图 | 成图、屏幕位置、焦点策略 → 独立窗口。发出复制、保存和关闭意图，不自行写剪贴板 |
| Pi 04 | 启动与系统服务 | 外部命令、快捷键 → Capture 或 PinClipboard。提供剪贴板、保存对话框和设置存取 |

## 代码落位

| 路径 | 包 | 职责 |
| --- | --- | --- |
| `pinshot/` | `pinshot` | 产品入口 `pinshot.main`：参数、Shell/Worker 与会话生命周期、编辑器与工具栏视图、标注交互、焦点、清理、退出码及文字/样式原生桥（`text.m`、`styles.m`） |
| `pkg/pin/` | `pin` | 贴图窗口、交互状态、纹理上传、复制意图与窗口/手势桥（`native.m`）（对应 Pi 03） |
| `pkg/pinclip/` | `pinclip` | 剪贴板 PNG 读写与 RGBA8 编解码（Pi 04 的系统服务部分） |
| `pkg/capture/` | `capture` | 单屏 ScreenCaptureKit 捕获（`screen.m`）、选区手势与 Retina 裁剪、窗口/像素边缘吸附（`snap.blood`、`selection.blood`），以及多屏虚拟画布、跨屏裁剪与多屏覆盖窗接线（`multiscreen.blood`、`pinshot/multiscreen.blood`）（Pi 01） |
| `pkg/edit/` | `edit` | 标注模型与命中测试、10 种编辑工具合成、撤销重做历史、离屏 RGBA8 预览导出，以及高亮/放大镜/取色器核心（`highlight.blood`、`loupe.blood`、`eyedropper.blood`，已接入 UI）（Pi 02） |
| `pkg/launch/` | `launch` | Unix 域套接字、单实例锁、纯请求状态机与 Shell/Worker 进程分离。贴图和编辑器 Runner 共用 `pinshot.receive`，产品事件循环消费 `launch.Native` |
| `pkg/hotkey/` | `hotkey` | Carbon 全局快捷键注册（通用 `KeySpec` 组合键与功能键）、冲突回退、重复抑制与队列；`Stub` 为离线模型 |
| `integrations/tinycast/` | Swift 薄适配 | 两个 `no-view` 命令，以固定参数调用 `open -g -n` 唤起 Pinshot，不传图像、不持有窗口（后续已移除） |
| `spikes/launch/` | C 离线程序与原生联调脚本 | 验证固定命令送达、调用方筛选、并发启动、崩溃接管与退出清理，不进入产品 |
| `spikes/focus/` | `focus` | P5 原生焦点和内存探针，仅作验证，不进入产品 |

依赖只从入口包和各 `pkg/` 包向外声明：workspace 的 `members` 用 `pkg/*` 自动纳入新增模块，`blood pkg lock` 由主控维护。Blood 的 `grants` 只覆盖传递依赖链；直接依赖所需的 `allow_ffi` 和 `allow_callbacks` 仍写在各包的 `package.blood`。`edit`、`pin`、`pinclip` 声明 `caps: []`，`capture` 声明 `caps: [.Stdio]`，`launch` 通过 FFI 处理本机进程通信，`hotkey` 通过 FFI 调用 Carbon，入口包使用 `.Env`、`.Stdio`、`.Fs`、`.Clock`。

当前产品包含六处最小 Objective-C/C 原生桥（Objective-C 均使用 `-fobjc-arc`）：

- `pkg/pin/native.m`：弹出贴图右键菜单，拖动时读取 AppKit 屏幕鼠标坐标，避免窗口跟随后本地坐标回授滞后；并将 Blood v0.0.26 未处理的 `NSEventTypeMagnify` 触控板捏合转换为 `EV_SCROLL` 送入滚轮路径（真机触控板方向与灵敏度待验）。
- `pkg/capture/screen.m`：通过 `ScreenCaptureKit` 截取鼠标所在显示器的单帧并直接光栅化到匿名 `mmap` 缓冲（立即 `CGImageRelease`），提供零拷贝外部纹理上传（`blood_ui_upload_external_pixels`）、按选区裁剪与边缘梯度吸附；退出编辑器时 `munmap` 立即归还内核。
- `pkg/pinclip/png_native.m`：通过 Apple `ImageIO`（`CGImageDestinationCreateWithDataConsumer` + 可增长 `mmap` 缓冲）将直通 RGBA8/RGB8 零拷贝编码为 PNG，避免大块 `malloc` 滞留。
- `pkg/desktop_ui/native.m`：提供菜单栏 `NSStatusItem`（菜单项在 `menuWillOpen:` 懒加载）、纯 CoreGraphics 轻量非激活 Toast（不引入 `NSVisualEffectView` / Metal / 启动期 SF Symbols）、偏好设置窗（运行在 Worker 内）、`pinshot_ui_post_wakeup` 事件驱动唤醒哨兵、`pinshot_ui_app_wait` 原生 RunLoop 等待及跨进程 `NSUserDefaults` 刷新。
- `pinshot/text.m` / `pinshot/styles.m`：`CoreText` / `CoreGraphics` 单行中英文标注栅格化，以及通过 `NSUserDefaults.standardUserDefaults` 读写样式与模式偏好。
- `pkg/hotkey/native.m`：通过 Carbon `RegisterEventHotKey` 注册全局快捷键，使用应用事件处理器抑制长按重复、排队并触发唤醒哨兵；冲突时回退并保留旧配置（不申请辅助功能或输入监控权限）。

跨进程与进程分离通道位于 `pkg/launch/`（纯 C，零 AppKit 依赖）：
- `pkg/launch/launch_native.c`：按用户私有目录维护单实例锁与对外 `launch.sock`，校验对端同 UID 与解析后的可执行路径一致，并通过私有关联 GCD 读监听源触发 `pinshot_ui_post_wakeup`。
- `pkg/launch/worker_native.c`：负责独立常驻模式下的 **Shell + 短生命周期 Worker** 分离架构。同二进制常驻壳（`run_shell`）仅持有 `launch.sock`、`ctrl.sock`、`NSStatusItem` 与 Carbon 热键，在原生 AppKit RunLoop 阻塞等待（~11–13 MiB，~0% CPU）；按需 `posix_spawn` 同路径 `Pinshot --worker`（持有 `worker.sock`）承载 ScreenCaptureKit、Metal 编辑器、贴图与偏好设置窗。Worker 在 0 贴图、无活动编辑、无排队命令且偏好窗关闭后热保活 2 秒即优雅退出，由操作系统彻底回收重型框架与堆碎片；命令模式（`--command`；原 Tinycast 入口已移除）在无常驻壳时继续作为单次短生命周期进程运行。

## 需要先约定的行为

**坐标与图像。** 屏幕记录保留显示器 ID、全局逻辑点边界和实际图像宽高。编辑层统一用显示器左上角为原点的逻辑点，平台边界负责翻转坐标和处理负偏移。按实际像素宽高与逻辑宽高的比值分别换算，裁剪左上向下取整，右下向上取整，限制在图内。100 × 60 点的整数对齐选区在 2× 图上应输出 200 × 120 像素，贴图初始仍显示 100 × 60 点。跨不同缩放屏幕的一次框选单独验证，尚未决定拼接策略。

**合成与所有权。** 标注以图像空间保存，预览和导出共享几何及文字布局。只合成裁剪后的底图与标注。成图独立持有选区像素，避免一张小贴图长期引用整屏缓冲。明确像素格式、行跨度、色彩空间和透明通道约定。纹理由所属窗口释放，按需编码 PNG。缩放只改显示尺寸，复制和保存均取成图。若预览与导出文字不一致，优先验证同一套 Core Graphics 和 Core Text 绘制路径。

**输入与焦点。** 输入法组合期间先交给输入法，再由文字编辑器确认文本，最后才轮到截图快捷键。仅当前接收键盘的贴图可响应 ⌘C。恢复旧窗与主动激活新窗分开处理，不能用「最后创建的贴图」代替键盘目标。切回其他应用后不得拦截复制。

**异步与退出。** 同时只允许一个截图编辑会话。重复截图请求建议唤回已有选区，其他命令按序处理。原生回调只回传带请求 ID 的结果，过期结果立即释放。取消、拒绝和失败共用清理流程，按 ID 恢复旧贴图，跳过已关闭项。命令模式仅在无窗口、无会话、无排队命令和在途工作时退出。独立模式保持热键监听，空闲不留屏幕静帧。

**隐私。** 不记录图像、剪贴板内容或输入文字。只有明确复制才写剪贴板，只有明确保存才持久化图片。先完成编码和校验，系统写入失败保留成图并提示重试。设置仅保存模式、快捷键和样式等偏好。

## P5 验证顺序与决策

1. **工具链。** 校验发布包、固定版本，跑通最小构建与测试。验证 Objective-C 文件可链接系统框架，得到可独立启动的最小应用。主控先固定共享接口与构建入口。
2. **贴图与资源。** Pi 03 做测试图面板，Pi 04 并行用固定样图验证剪贴板，主控集成并测量空窗与多窗成本。覆盖 [A2、A3、A5、A9](PRD.md)，用模拟隐藏与恢复提前检查 A4。无需真实截图。
3. **截图与编辑。** Pi 01 接单帧捕获，Pi 02 同时用固定图做编辑、中文输入和离屏导出。主控验证两者像素一致性、权限拒绝、旧窗恢复和启动器不入镜。覆盖 A1、A4、A8、A9。
4. **生命周期。** 验证启动参数、运行中再次调用、快捷键冲突及模式切换。实测签名重建后的授权状态，覆盖 A6、A7。按 [PRD 性能要求](PRD.md) 对照 macshot，记录样本数及未测场景。

若 Blood 面板的焦点或内存表现不达预期，先用同一张图对照原生 NSPanel，仅替换贴图层评估成本。若必须改变主语言、维护上游分支或放弃核心交互，带复现步骤和测量数据回来讨论。P5 结束前不锁定整套实现。
