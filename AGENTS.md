# Pinshot

面向 Apple Silicon macOS 的轻量截图与贴图工具，使用 Blood 构建原生应用。

## 文档索引

- [使用、构建和项目结构](README.md)
- [P8 待验收事项](docs/roadmap.md)
- [当前验证、复现方式和已知边界](docs/native-validation.md)
- [历史资料索引](docs/archive/README.md)，含已结束的功能迁移计划、原始路线图、分阶段实测与交互原型

## Blood 工具链与 Skill

- 在仓库根运行 `scripts/bootstrap.sh` 获取锁定版本的 Blood（当前 `0.0.26`，见 `workspace.blood`），并自动将内置官方 Blood skill 链接到 `.agents/skills/blood/`（源目录 `.local-tools/share/skill/`）。
- 修改 `.blood`、`package.blood` 或 `workspace.blood` 前，先阅读 `.agents/skills/blood/SKILL.md`（或通过已加载的 `blood` skill）。
- 优先使用项目内 `.local-tools/blood` 的内置查询，不要凭记忆猜 Blood 语法或手写已有标准库能力：
  - `blood guide <topic>`（如 `packages`、`ffi`、`effects`、`ui`、`testing`、`traps`）
  - `blood map --sig 'std.*'` / `blood pkg search <kw>` / `blood show --docs <sym>`

## 开发与验证

- **快速内循环**：修改 Blood 后先跑定向测试，如 `PATH="$PWD/.local-tools:$PATH" blood --frozen test <target>`。
- **整合门禁**：运行 `scripts/verify.sh`（依次执行 `bootstrap.sh`、`blood pkg fetch`、`blood --frozen check/lint/test`、原生离线检查 `check-screen`/`check-text`/`check-png`、`spikes/launch` 自检、`check-launch`/`check-mode-prefs`/`hotkey` stub/`desktop_ui/check-native.sh`、`scripts/build.sh app`、启动参数与 `scripts/check-shell-worker.sh`）。
- **仅打包**：`scripts/build.sh [app|focus]`，默认 `app` 生成 `build/Pinshot.app` 并执行 plist 校验与签名验证。签名身份选择见 [README](README.md)。
- **焦点与内存探针**：`scripts/check-focus.sh [background|foreground]`。
- 原生窗口与真实系统行为需单独验证。快捷键探针用 `scripts/check-hotkeys.sh`，生成图窗口联调用 `scripts/check-session.sh`。在 `docs/native-validation.md` 记录实测结果，待验收场景维护在 `docs/roadmap.md`。

## 代码结构与原生桥接

- `pinshot/`：产品入口包（`pinshot.main`），含编辑器视图与 CoreText / 样式偏好桥接（`text.m`、`styles.m`）。
- `pkg/`：工作区子包（`workspace.blood` 通过 `pkg/*` 自动纳入），当前包含 `capture`、`edit`、`pin`、`pinclip`、`launch`、`hotkey`、`desktop_ui`。
- `spikes/focus/`：原生焦点与内存探针，仅用于验证，不进入 `Pinshot.app`。
- 原生 Objective-C 桥接仅限 Blood 确有缺口的系统能力，须开启 `-fobjc-arc` 保持最小边界，并尽量配套无头检查（如 `scripts/check-screen.m`、`scripts/check-text.m`）。

## 测试与隐私护栏

- 自动测试默认使用生成图片与 `ui.desktop.Host.Memory`。
- **禁止**在自动测试中读写用户通用剪贴板、抓取真实屏幕或触发 macOS 隐私授权弹窗。
- **禁止**把用户截图、剪贴板内容或输入文字写入日志或非显式保存的磁盘文件。

## 协作与 Git 约束

- 共享入口（`pinshot/`）、`package.lock`、`workspace.blood`、`scripts/`、`packaging/` 与最终提交由主控统一维护。
- 保留 `docs/archive/` 与 `docs/prototypes/` 等原始参考文件。
- 避免暂存本地工具链、自动生成的 skill 链接与构建产物（`.local-tools/`、`.agents/skills/blood`、`build/`、`.blood/`）。
