# Pinshot

为 Apple Silicon Mac 做的轻量截图与贴图工具。目标流程是框选、标注、直接复制，或把图片钉在桌面上。项目正在验证单屏截图、原位编辑和贴图焦点。

## 项目结构

| 路径 | 内容 |
| --- | --- |
| `pinshot/` | 产品入口包（`pinshot.main`）：启动参数、事件循环生命周期和退出码 |
| `pkg/capture/`、`pkg/edit/` | 单屏捕获、选区手势、裁剪、矩形、箭头与文字合成、撤销重做 |
| `pkg/pin/` | 贴图窗口、交互状态、纹理上传与复制意图 |
| `pkg/pinclip/` | 剪贴板 PNG 读写、RGBA8 编解码与 PNG 另存为 |
| `pkg/launch/`、`spikes/launch/` | 请求排队与退出策略、跨进程命令离线探针，尚未接入应用 |
| `spikes/focus/` | 原生焦点和内存探针，仅用于验证，不进入 Pinshot.app |
| `docs/` | 产品、交互、架构与验证记录 |
| `scripts/`、`packaging/` | 工具链引导、门禁、构建与打包模板 |

新增模块放在 `pkg/` 下并由 `workspace.blood` 纳入。共享入口、依赖锁和 workspace 配置由主控统一维护。

## 本地开发

需要 Apple Silicon、macOS 15+、Xcode Command Line Tools 16.3+。本机验证环境见[原生验证记录](docs/native-validation.md)。

```sh
scripts/verify.sh      # 门禁：check、lint、test、原生离线检查与原生构建
scripts/build.sh       # 只构建 build/Pinshot.app
open -g -n build/Pinshot.app
```

首次运行下载并校验 Blood 0.0.26，解压到项目内的 `.local-tools/`，并将内置官方 Blood skill 链接到 `.agents/skills/blood/` 供 coding agent 使用。首次获取依赖需要访问 GitHub。构建产物写入 `build/`，仅使用本地临时签名。应用默认打开两张生成的测试图。可尝试拖动、滚轮或触控板捏合缩放、双击或 Esc 关闭。**按 ⌘C 会将当前贴图的原始像素编码为 PNG，替换系统剪贴板内容。** 最后一张关闭后退出。

右键贴图可复制、另存为 PNG、恢复初始显示尺寸或关闭。恢复尺寸以当前贴图中心为准，保留 Retina 或剪贴板图片首次显示时的比例。

用 `build/Pinshot.app/Contents/MacOS/Pinshot --help` 查看入口。每次最多指定一个选项，未知或多余参数返回退出码 64，不打开窗口、截图或读取剪贴板。

### 试用交互编辑器

```sh
open -g -n build/Pinshot.app --args --edit
```

在 720 × 440 点的生成图上拖出选区。拖动边缘或八个手柄调整范围，按住空格拖动选区。在选区内拖动画矩形，点「箭头」后从箭尾拖到箭尖。⌘Z 撤销，⇧⌘Z 重做。移动选区时标注留在原图位置，重新扩大范围可再次看到。

- 点「文字」，再点选区内的文字起点。输入单行文字，中文选词后按回车确认标注，Esc 放弃当前文字。输入期间 ⌘C 只用于文字。
- 点颜色按钮循环切换红、蓝、绿、黄。旁边的数字按钮切换线宽（3、5、1 点）或字号（18、26、14 点）。只影响后续标注，重启沿用上次的样式。
- 退出文字输入后，按回车、⌘C 或点「复制」会写入系统剪贴板并退出编辑。写入失败可重试。
- 点「保存」或按 ⌘S，选择 PNG 路径。保存成功后结束编辑，取消或失败可继续标注。贴图上按 ⌘S 会保存原分辨率图片并保留窗口。保存不改剪贴板。
- 点「置顶」保留剪贴板，在选区位置打开贴图。此时按 ⌘C 才复制原分辨率成图。
- 按 Esc 或点「取消」退出。此入口使用生成图，无需录屏权限。

### 截取鼠标所在屏幕

```sh
open -g -n build/Pinshot.app --args --capture
```

此命令会请求 macOS 屏幕录制权限，获取鼠标所在显示器的一帧，再进入同一编辑器。除主动保存外，截图仅在内存中处理。当前支持 1× 和 2× 单屏，无法跨屏框选。尚未实机验收授权和真实画面。需要查看错误提示时，可直接运行 `build/Pinshot.app/Contents/MacOS/Pinshot --capture`。

已有贴图时，让贴图获得焦点并按 **⌘N** 再次截图。同一进程内的旧贴图会暂时隐藏，置顶、复制、取消或捕获失败后恢复。另开进程不会联动隐藏其他进程的贴图。⌘N 仅在贴图窗口生效。

### 其他入口

用固定样图验证裁剪和标注时，运行以下命令。它会在生成的 2× 图上裁出 480 × 280 像素，画好红框后以 240 × 140 点显示。选区与红框位置固定，无需屏幕录制权限。缩放后按 ⌘C 仍复制原尺寸成图。

```sh
open -g -n build/Pinshot.app --args --sample
```

单独试用剪贴板贴图时，先复制一张图片，再运行以下命令。该入口主动读取一次系统剪贴板，无图时在终端提示并退出。当前每次启动都是独立进程。

```sh
build/Pinshot.app/Contents/MacOS/Pinshot --clipboard
```

运行 `scripts/check-focus.sh` 可单独验证窗口焦点和纹理回收。默认后台启动，使用 `scripts/check-focus.sh foreground` 可对照前台启动。它通过 `scripts/build.sh focus` 构建 `FocusProbe.app`，短暂打开多个空面板并自动退出，不读取剪贴板或申请屏幕录制权限。

运行 `scripts/check-session.sh` 可在 macOS 桌面单独验证编辑期间关闭末张贴图和取消后处理排队命令。它短暂打开生成图窗口，使用内存剪贴板，自动退出。常规门禁只运行无窗口的跨进程探针。

## 项目资料

- [产品需求与验收](docs/PRD.md) · [交互设计](docs/interaction-design.md) · [浏览器原型](docs/prototypes/pinshot.html)
- [路线图](docs/roadmap.md) · [Blood 调研](docs/technical-research.md) · [架构提案](docs/architecture.md) · [原生验证记录](docs/native-validation.md)
- [Agent 协作规则](AGENTS.md)
