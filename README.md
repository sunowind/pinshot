# Pinshot

为 Apple Silicon Mac 做的轻量截图与贴图工具。截图、标注和贴图都在本机完成，默认不保存历史。

| 想做什么 | 默认操作 |
| --- | --- |
| 截图发给别人 | ⌘⇧X 框选，可直接画框。双击选区、回车或 ⌘C 复制 |
| 把截图留在桌面 | 框选后按 ⌘P 或点「置顶」，剪贴板保持原样 |
| 把已有图片钉到桌面 | ⌘⇧V 从剪贴板贴图 |
| 操作贴图 | 拖动移动，滚轮或捏合缩放，⌘0 复原，⌘C 复制原图，双击关闭 |

## 项目结构

| 路径 | 内容 |
| --- | --- |
| `pinshot/` | 产品入口包（`pinshot.main`）：启动参数、事件循环生命周期和退出码 |
| `pkg/capture/` | 单/多屏 ScreenCaptureKit 捕获、虚拟画布与跨屏裁剪、选区手势、窗口与像素边缘吸附 |
| `pkg/edit/` | 标注模型、命中测试、撤销重做与离屏 RGBA8 合成（含矩形/椭圆/直线/箭头/画笔/荧光笔/脱敏/序号/文字及高亮/放大镜/取色器核心） |
| `pkg/pin/` | 贴图窗口、交互状态、纹理上传与复制意图 |
| `pkg/pinclip/` | 剪贴板 PNG 读写、RGBA8 编解码与 PNG 另存为 |
| `pkg/launch/`、`spikes/launch/` | 跨进程命令、请求排队与退出策略，以及独立联调探针 |
| `pkg/hotkey/` | Carbon 全局快捷键注册（支持通用 `KeySpec` 组合键与功能键）、冲突回退、按键队列与离线模型 |
| `pkg/desktop_ui/` | 状态栏图标与菜单、按需创建的原生设置窗口、非抢焦 Toast 提示与录屏权限引导 |
| `integrations/tinycast/` | Tinycast 薄适配扩展、固定命令打包与离线验证 |
| `spikes/focus/` | 原生焦点和内存探针，仅用于验证，不进入 Pinshot.app |
| `docs/` | 产品、交互、架构与验证记录 |
| `scripts/`、`packaging/` | 工具链引导、门禁、构建与打包模板 |

新增模块放在 `pkg/` 下并由 `workspace.blood` 纳入。共享入口、依赖锁和 workspace 配置由主控统一维护。

## 本地开发

需要 Apple Silicon、macOS 15+、Xcode Command Line Tools 16.3+。本机验证环境见[原生验证记录](docs/native-validation.md)。

```sh
scripts/verify.sh      # 门禁：check、lint、test、原生离线检查与原生构建
scripts/build.sh       # 只构建 build/Pinshot.app（含 AppIcon.icns；可用 PINSHOT_CODESIGN_IDENTITY 指定签名证书）
scripts/install.sh     # 将构建产物安装到 /Applications/Pinshot.app
open build/Pinshot.app
```

首次运行下载并校验 Blood 0.0.26，解压到项目内的 `.local-tools/`，并将内置官方 Blood skill 链接到 `.agents/skills/blood/` 供 coding agent 使用。首次获取依赖需要访问 GitHub。构建产物写入 `build/`，默认使用本地临时签名（也可通过 `PINSHOT_CODESIGN_IDENTITY` 指定本机证书以在重编后保留屏幕录制权限）。

直接双击或 `open build/Pinshot.app` 默认进入**独立常驻模式**：在顶部菜单栏显示图标，并自动注册全局快捷键（默认 **`⌘⇧X` 截图**、**`⌘⇧V` 剪贴板贴图**）。点击菜单栏图标可直接截图、从剪贴板贴图、打开**快捷键与偏好设置**（支持点击录制任意组合键/功能键、切换独立/仅命令模式、查看录屏权限与开机自启动）或退出应用。剪贴板无图、复制/保存完成、快捷键冲突或缺少录屏权限时均会给出界面提示。

如需查看两张生成测试图的离线演示，请显式运行 `open -g -n build/Pinshot.app --args --demo`。贴图可拖动、滚轮/触控板捏合或 `⌘+`/`⌘-`/`⌘0` 缩放与复原、双击或 `Esc`/`⌘W` 关闭。**按 ⌘C 会将当前贴图的原始像素编码为 PNG，替换系统剪贴板内容。** 最后一张关闭后退出。

右键贴图可复制、另存为 PNG、恢复初始显示尺寸或关闭。缩放与恢复尺寸均以当前贴图中心为准，保留 Retina 或剪贴板图片首次显示时的比例。

用 `build/Pinshot.app/Contents/MacOS/Pinshot --help` 查看入口。每次最多指定一个入口选项（`--standalone` 后跟两个字母），未知或多余参数返回退出码 64，不打开窗口、截图或读取剪贴板。

### 试用交互编辑器

```sh
open -g -n build/Pinshot.app --args --edit
```

在 720 × 440 点的生成图上拖出选区（真实截屏支持窗口悬停单击吸附、`Tab` 切换候选与像素边缘吸附）。拖动边缘或八个手柄调整范围，按住空格拖动选区。工具栏提供选择（`V`）、矩形（`R`）、椭圆（`O`）、直线（`L`）、箭头（`A`）、画笔（`P`）、荧光笔（`M`）、脱敏（`B`，马赛克/模糊/实心）、聚光灯高亮（`H`）、放大镜（`G`，2×/3×/4×）、序号（`N`）、文字（`T`）与取色器（`I`，7×7 放大网格 HUD，点击复制 `#RRGGBB` / `rgb(...)`）共 13 种工具；选中已有标注后可拖动、缩放、改样式、方向键微调或 `Delete` 删除；⌘Z 撤销，⇧⌘Z 重做。移动选区时标注留在原图位置，重新扩大范围可再次看到。

- 点「文字」，再点选区内的文字起点。输入文字（粘贴的换行会转为空格），中文选词后按回车确认标注，Esc 放弃当前文字。输入期间 ⌘C 只用于文字。
- 点颜色按钮循环切换红、蓝、绿、黄（脱敏工具下切换马赛克/模糊/实心）。旁边的尺寸按钮切换线宽（3、5、1 点）、字号（18、26、14 点）或脱敏强度。未选中标注时仅影响后续标注，重启沿用上次样式。
- 退出文字输入后，**双击选区内部**、按回车、⌘C 或点「复制」会写入系统剪贴板并退出编辑（双击工具栏按钮与选区边框手柄不误触发）。写入失败可重试。
- 点「保存」或按 ⌘S，选择 PNG 路径。开启快速保存后跳过弹窗，遇到同名文件自动编号。保存成功后结束编辑，取消或失败可继续标注。贴图上按 ⌘S 会保存原分辨率图片并保留窗口。保存不改剪贴板。
- 点「置顶」或按 ⌘P 在选区位置打开贴图，保留剪贴板内容。贴图获得焦点后按 ⌘C 才复制原分辨率成图。输入文字时先按回车确认。单按 P 仍为画笔。
- 点「取消」直接退出。Esc 优先放弃当前操作或取消标注选择，再按退出。此入口使用生成图，无需录屏权限。

### 截取鼠标所在屏幕

```sh
open -g -n build/Pinshot.app --args --capture
```

此命令会请求 macOS 屏幕录制权限，按指针所在屏优先串行捕获所有 1×/2× 显示器的内存静帧（每屏独立匿名 `mmap` 与覆盖窗），再进入同一编辑器支持跨屏框选、标注、取色与原位贴图。除主动保存外，截图仅在内存中处理，结束、取消或失败后立即释放全部屏幕缓冲。真实多屏/全屏空间与授权延续性待在 P8 实机验收。需要查看错误提示时，可直接运行 `build/Pinshot.app/Contents/MacOS/Pinshot --capture`。

已有贴图时，让贴图获得焦点并按 **⌘N** 再次截图。同一进程内的旧贴图会暂时隐藏，置顶、复制、取消或捕获失败后恢复。通过同一路径运行的 `--capture`、`--clipboard`、`--standalone` 和 `--command` 共用一个主进程。`--edit` 与 `--sample` 独立运行；未保存独立模式时，无参演示也独立运行。⌘N 仅在贴图窗口生效。

### 其他入口

用固定样图验证裁剪和标注时，运行以下命令。它会在生成的 2× 图上裁出 480 × 280 像素，画好红框后以 240 × 140 点显示。选区与红框位置固定，无需屏幕录制权限。缩放后按 ⌘C 仍复制原尺寸成图。

```sh
open -g -n build/Pinshot.app --args --sample
```

单独试用剪贴板贴图时，先复制一张图片，再运行以下命令。该入口主动读取一次系统剪贴板，无图时在终端提示并退出。编辑时再次截图会保留当前选区，贴图请求排队，轮到它时才读取剪贴板。最多等待 8 个请求。

```sh
build/Pinshot.app/Contents/MacOS/Pinshot --clipboard
```

后续进程返回 0 表示主进程已接收命令，实际操作结果由主进程报告。投递失败、队列已满或回执超时返回 8。超时后请先确认窗口状态，避免重复贴图。

### 独立快捷键与模式切换

```sh
open -g -n build/Pinshot.app --args --standalone G H
```

`--standalone [X V]` 启用独立模式并注册 ⌘⇧X 截图、⌘⇧V 贴图，同时记入偏好；省略字母时使用上次保存的组合，首次为 X、V。`--command` 切回命令模式，释放快捷键监听并记住已停用；命令模式在没有贴图、进行中请求和排队请求时退出。之后以 `--standalone` 启动会恢复上次记录的组合。偏好通过应用标准偏好域（bundle 标识 `local.pinshot`）写入 `PinshotLaunchKeysV1`，由 CLI 与 Launch Services 共用。快捷键冲突或注册失败时提示并保留原配置。

无参启动默认直接进入独立常驻模式（常驻壳仅维护菜单栏图标、全局快捷键与本机 IPC，空闲约 11–13 MiB / ~0% CPU；按需拉起同二进制 `--worker` 承载截图、编辑、贴图与偏好设置窗，空闲 2 秒后自动退出归还系统内存）；如需离线演示贴图请使用 `--demo`。

运行 `scripts/check-hotkeys.sh` 可在 macOS 桌面验证真实 Carbon 注册、长按抑制、冲突回退、换键与释放；它短暂注册 ⌘⇧G、⌘⇧H 并向本进程直接投递事件，不发送系统按键，需这两个组合未被其他程序占用。`pkg/hotkey/check-native-stub.sh` 使用假 Carbon 头文件编译真实 `native.m` 验证状态机，不链接 Carbon；常规门禁运行后者，前者为显式桌面探针。`scripts/check-mode-prefs.sh` 在临时真实 `.app` bundle 中验证模式偏好跨进程持久化，常规门禁运行。

## Tinycast 适配

`integrations/tinycast/` 提供 `capture` 与 `pin-clipboard` 两个 Tinycast `no-view` 命令。扩展只按固定参数调用 `/usr/bin/open -g -n <绑定的 Pinshot.app> --args --capture|--clipboard`，不透传命令参数，stdin/stdout/stderr 隔离到空设备，不读取剪贴板也不持有窗口。

```sh
integrations/tinycast/build.sh   # 生成 build/pinshot.tcext，绑定 build/Pinshot.app
integrations/tinycast/verify.sh
```

构建复用相邻只读仓库 `../tinycast-extensions`，不会安装到 Tinycast 宿主或创建宿主符号链接。说明见 [integrations/tinycast/README.md](integrations/tinycast/README.md)。

运行 `scripts/check-focus.sh` 可单独验证窗口焦点和纹理回收。默认后台启动，使用 `scripts/check-focus.sh foreground` 可对照前台启动。它通过 `scripts/build.sh focus` 构建 `FocusProbe.app`，短暂打开多个空面板并自动退出，不读取剪贴板或申请屏幕录制权限。

运行 `scripts/check-session.sh` 可在 macOS 桌面单独验证编辑期间关闭末张贴图和取消后处理排队命令。它在独立临时目录启动一个原生窗口进程，由三个新进程依次请求截图、重复截图和剪贴板贴图。测试使用生成图和内存剪贴板，自动退出。常规门禁只运行无窗口的跨进程探针。

## 项目资料

- [路线图](docs/roadmap.md) · [分阶段功能迁移计划](docs/migration-plan.md) · [原生验证记录](docs/native-validation.md)
- 历史归档：[产品需求与验收](docs/archive/PRD.md) · [交互设计](docs/archive/interaction-design.md) · [Blood 调研](docs/archive/technical-research.md) · [架构提案](docs/archive/architecture.md) · [浏览器原型](docs/prototypes/pinshot.html)
- [Agent 协作规则](AGENTS.md)
