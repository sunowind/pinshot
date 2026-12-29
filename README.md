# Pinshot

为 Apple Silicon Mac 做的轻量截图与贴图工具。目标流程是框选、标注、直接复制，或把图片钉在桌面上。项目正在验证 Blood 原生窗口和图片剪贴板，尚未接入系统截图。

## 本地开发

需要 Apple Silicon、macOS 15+、Xcode Command Line Tools 16.3+。本机验证环境见[原生验证记录](docs/native-validation.md)。

```sh
scripts/build.sh
.local-tools/blood --frozen test
open -g -n build/Pinshot.app
```

首次运行下载并校验 Blood 0.0.26，解压到项目内的 `.local-tools/`。首次获取依赖需要访问 GitHub。构建产物写入 `build/`，仅使用本地临时签名。应用默认打开两张生成的测试图。可尝试拖动、滚轮缩放、双击或 Esc 关闭。**按 ⌘C 会将当前贴图的原始像素编码为 PNG，替换系统剪贴板内容。** 最后一张关闭后退出。

单独试用剪贴板贴图时，先复制一张图片，再运行以下命令。该入口主动读取一次系统剪贴板，无图时在终端提示并退出。当前每次启动都是独立进程。

```sh
build/Pinshot.app/Contents/MacOS/Pinshot --clipboard
```

运行 `scripts/check-focus.sh` 可单独验证窗口焦点和纹理回收。该实验短暂打开多个空面板并自动退出，不读取剪贴板或申请屏幕录制权限。

## 项目资料

- [产品需求与验收](docs/PRD.md) · [交互设计](docs/interaction-design.md) · [浏览器原型](docs/prototypes/pinshot.html)
- [路线图](docs/roadmap.md) · [Blood 调研](docs/technical-research.md) · [架构提案](docs/architecture.md)
