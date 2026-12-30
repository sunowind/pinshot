# Pinshot

[English](README.md) · **简体中文**

为 Apple Silicon Mac 做的轻量截图与贴图工具。打开 Pinshot 后，应用在后台常驻，默认显示菜单栏图标，全局快捷键在其他应用中也能使用。截图、标注和贴图都在本机完成，默认不保存历史。

| 想做什么 | 默认操作 |
| --- | --- |
| 截图并复制 | ⌘⇧X 框选，直接拖动画框。双击选区、按回车或 ⌘C 复制 |
| 把截图留在桌面 | 框选后按 ⌘P 或点「置顶」，保留剪贴板原内容 |
| 把已有图片钉到桌面 | ⌘⇧V 从剪贴板贴图 |
| 操作贴图 | 拖动移动，滚轮或捏合缩放，⌘0 复原，⌘C 复制原图，双击关闭 |

首次截图需要 macOS 屏幕录制权限。点击菜单栏图标可截取区域、截取指针所在屏幕，或延时 3 秒、5 秒截图。在「偏好设置」中可录制快捷键、查看权限、设置登录自启与快速保存目录。快捷键冲突时请换用其他组合。

在「偏好设置 → 通用」开启「隐藏菜单栏图标」后，全局快捷键仍然可用，重启后也会保留选择。要恢复图标，在 Pinshot 运行时从 Finder 或 Spotlight 再次打开它，进入偏好设置并关闭该选项。版本和构建号可在「偏好设置 → 关于」查看。

## 构建与安装

需要 Apple Silicon、macOS 15+ 和 Xcode Command Line Tools 16.3+。在仓库根目录运行以下命令即可从源码试用。

```sh
scripts/build.sh
open build/Pinshot.app
```

日常使用可运行 `scripts/install.sh --open`。它会重新构建、停止正在运行的已安装版本、替换 `/Applications/Pinshot.app` 并启动。请先处理尚未保存的贴图。省略 `--open` 可只安装。

也可用 Homebrew 安装最新发布版本：

```sh
brew install --cask sunowind/tap/pinshot
```

发布包使用临时签名，重新安装或升级后 macOS 可能要求重新授予屏幕录制权限。升级命令：`brew upgrade --cask --greedy sunowind/tap/pinshot`。

首次构建会下载并校验 Blood 0.0.26，安装到 `.local-tools/`，获取锁定依赖，并链接项目内的 Blood skill。构建脚本优先使用 `PINSHOT_CODESIGN_IDENTITY` 指定的签名身份，其次查找名称含 Pinshot 的身份或其他可用身份。没有可用身份时使用临时签名，重新安装后可能需要重新授权。

## 截图和标注

真实截图支持悬停选择窗口、单击吸附、Tab 切换候选和按住 Option 暂停边缘吸附。可跨屏框选，拖动边缘或手柄调整范围，按住空格拖动整个选区。移动选区时标注保留在原图位置。

| 工具 | 按键 |
| --- | --- |
| 选择、矩形、椭圆、直线、箭头 | V、R、O、L、A |
| 画笔、荧光笔、脱敏、聚光灯高亮、放大镜 | P、M、B、H、G |
| 序号、文字、取色器 | N、T、I |

- 选中标注后可拖动、缩放、修改样式、用方向键微调或按 Delete 删除。⌘Z 撤销，⇧⌘Z 重做。颜色、粗细、字号等样式会保留到下次使用。
- 文字输入时回车先确认文字，Esc 放弃当前输入，⌘C 只用于文字。取色器可复制十六进制或 RGB 色值。
- ⌘S 保存 PNG，成功后结束编辑。快速保存会跳过对话框并给重名文件自动编号。取消或保存失败时可继续编辑。保存不改剪贴板。
- 「取消」直接退出。Esc 先放弃当前操作或取消选择，再按退出。

## 贴图

按 ⌘P 置顶后，贴图获得焦点即可用 ⌘C 复制含标注的原分辨率图片。⌘+、⌘- 和 ⌘0 可缩放或恢复显示尺寸。⌘S 另存为 PNG 并保留窗口，Esc 或 ⌘W 关闭。右键也可复制、保存、复原或关闭。

贴图获得焦点时按 ⌘N 再次截图。已有贴图会暂时隐藏，完成、取消或捕获失败后恢复。编辑期间再次请求截图会沿用当前编辑会话，贴图请求排队，轮到时才读取剪贴板。

## 命令行与生成图演示

日常使用直接打开应用即可。脚本调用和开发调试可使用以下入口，每次只选一项。

```sh
open -g -n build/Pinshot.app --args --capture
open -g -n build/Pinshot.app --args --clipboard
build/Pinshot.app/Contents/MacOS/Pinshot --help
```

| 参数 | 行为 |
| --- | --- |
| 无参数 | 启动后台常驻模式，恢复上次快捷键，首次使用 ⌘⇧X 和 ⌘⇧V |
| `--capture`、`--clipboard` | 请求区域截图或从系统剪贴板贴图 |
| `--standalone` | 启用常驻和已保存的快捷键。可追加两个不同字母，例如 `--standalone G H` 设为 ⌘⇧G 和 ⌘⇧H |
| `--command` | 切到「仅命令行」，隐藏菜单栏图标、释放快捷键，任务结束且无窗口时退出。下次无参数启动会恢复常驻 |
| `--edit`、`--demo`、`--sample` | 分别用生成图演示交互编辑、双贴图和固定裁剪贴图。无需录屏权限，手动复制仍会写入系统剪贴板 |

同一路径的应用会将截图、贴图与模式切换请求发给运行中的实例。直接调用可执行文件时，后续进程返回 0 表示请求已接收，操作结果由主进程报告。投递失败返回 8，超时后先检查窗口状态，避免重复贴图。未知或多余参数返回 64。

## 开发与验证

菜单栏进程负责全局快捷键和本机命令，按需启动同一可执行文件的 Worker 处理截图、编辑、贴图和设置窗口。常驻模式下 Worker 空闲约 2 秒后退出。

| 路径 | 职责 |
| --- | --- |
| [pinshot/](pinshot/) | 应用入口、事件循环、编辑器、文字与样式偏好 |
| [capture](pkg/capture/) · [edit](pkg/edit/) | 多屏捕获、框选与吸附、标注、撤销重做和图像合成 |
| [pin](pkg/pin/) · [pinclip](pkg/pinclip/) | 贴图交互、剪贴板与 PNG 读写 |
| [launch](pkg/launch/) · [hotkey](pkg/hotkey/) · [desktop_ui](pkg/desktop_ui/) | 跨进程命令、快捷键、菜单栏、偏好设置与提示 |
| [scripts/](scripts/) · [packaging/](packaging/) · [spikes/](spikes/) | 构建、验证、打包模板和独立探针 |

运行 `scripts/verify.sh` 检查 Blood 代码、执行测试和原生探针，并构建应用、校验签名和启动行为。需桌面会话的探针和已知限制见[验证记录](docs/native-validation.md)。

[GitHub Actions](.github/workflows/verify.yml) 在推送到 `main` 或提交 PR 时运行同一脚本，跳过仅修改 Markdown 或 `docs/` 的变更。也可在 Actions → Verify 中手动运行。推送与 `packaging/Info.plist` 中 `CFBundleShortVersionString` 匹配的 `v*` 标签会运行 [Release](.github/workflows/release.yml)，使用临时签名构建并发布 `Pinshot.zip`。

[当前验收计划](docs/roadmap.md) · [历史计划与原型](docs/archive/README.md) · [协作规则](AGENTS.md)
