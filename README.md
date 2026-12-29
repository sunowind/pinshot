# Pinshot

为 Apple Silicon Mac 做的轻量截图与贴图工具。目标流程是框选、标注、直接复制，或把图片钉在桌面上。项目正在验证 Blood 原生窗口和图片剪贴板，尚未接入系统截图。

## 项目结构

| 路径 | 内容 |
| --- | --- |
| `pinshot/` | 产品入口包（`pinshot.main`）：启动参数、事件循环生命周期和退出码 |
| `pkg/capture/`、`pkg/edit/` | 单屏选区手势、坐标换算、裁剪、红框合成与撤销重做 |
| `pkg/pin/` | 贴图窗口、交互状态、纹理上传与复制意图 |
| `pkg/pinclip/` | 剪贴板 PNG 读写与 RGBA8 编解码 |
| `spikes/focus/` | 原生焦点和内存探针，仅用于验证，不进入 Pinshot.app |
| `docs/` | 产品、交互、架构与验证记录 |
| `scripts/`、`packaging/` | 工具链引导、门禁、构建与打包模板 |

新增模块放在 `pkg/` 下并由 `workspace.blood` 纳入。共享入口、依赖锁和 workspace 配置由主控统一维护。

## 本地开发

需要 Apple Silicon、macOS 15+、Xcode Command Line Tools 16.3+。本机验证环境见[原生验证记录](docs/native-validation.md)。

```sh
scripts/verify.sh      # 门禁：check、lint、test 和原生构建
scripts/build.sh       # 只构建 build/Pinshot.app
open -g -n build/Pinshot.app
```

首次运行下载并校验 Blood 0.0.26，解压到项目内的 `.local-tools/`。首次获取依赖需要访问 GitHub。构建产物写入 `build/`，仅使用本地临时签名。应用默认打开两张生成的测试图。可尝试拖动、滚轮或触控板捏合缩放、双击或 Esc 关闭。**按 ⌘C 会将当前贴图的原始像素编码为 PNG，替换系统剪贴板内容。** 最后一张关闭后退出。

### 试用交互编辑器

```sh
open -g -n build/Pinshot.app --args --edit
```

在 720 × 440 点的生成图上拖出选区。拖动边缘或八个手柄调整范围，按住空格拖动选区。在选区内拖动画红框，⌘Z 撤销，⇧⌘Z 重做。移动选区时标注留在原图位置，重新扩大范围可再次看到。

- 按回车、⌘C 或点「复制」会写入系统剪贴板并退出编辑。写入失败可重试。
- 点「置顶」保留剪贴板，在选区位置打开贴图。此时按 ⌘C 才复制原分辨率成图。
- 按 Esc 或点「取消」退出。此入口不抓屏，暂只支持红框。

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

## 项目资料

- [产品需求与验收](docs/PRD.md) · [交互设计](docs/interaction-design.md) · [浏览器原型](docs/prototypes/pinshot.html)
- [路线图](docs/roadmap.md) · [Blood 调研](docs/technical-research.md) · [架构提案](docs/architecture.md)
