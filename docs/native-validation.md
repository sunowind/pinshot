# Pinshot 验证记录

2026-12-29 · Apple Silicon，macOS 27.3.1，Blood 0.0.26 · Pinshot 0.1.5（构建 6）

## 0.1.5（构建 6）菜单栏图标与关于页

- 升版后 `scripts/verify.sh` 通过，lint 零告警，243 项 Blood 测试通过（189 项执行，54 项缓存）。应用构建、签名校验与 Worker 隔离检查通过。
- `scripts/install.sh --open` 从 0.1.4（构建 5）覆盖安装到 `/Applications/Pinshot.app`。安装后的版本、构建号和可执行文件与构建产物一致，严格签名校验通过，签名要求未变。新进程从安装目录启动并监听 `launch.sock` 和 `ctrl.sock`。
- [菜单栏探针](../scripts/check-menu-bar.m) 确认状态菜单和应用菜单都保留「偏好设置」，没有「关于」或「检查更新」项，设置工具栏仍有「关于」页。独立设置进程切换图标后，常驻进程能读到变化。隐藏后重新启动不创建图标，再次用 `open` 打开临时应用收到一次打开设置的事件，恢复图标后菜单仍可用。
- macOS 对临时应用输出了 `sandbox_extension_issue_file_to_process` 警告，探针断言均通过。安装后未实测图标开关、登录自启、实体快捷键、屏幕录制授权或界面显示。

[0.1.3 与 0.1.4 的验证记录](archive/version-validation.md)包含快捷键、原生会话和早期覆盖安装结果。待实测场景见[验收计划](roadmap.md)。

## 复现方式

在仓库根目录运行 `scripts/verify.sh`。只检查启动逻辑时，先完成首次构建，再运行以下命令。

```sh
PATH="$PWD/.local-tools:$PATH" blood --frozen test pinshot/startup_tests.blood
scripts/check-mode-prefs.sh
```

下列探针需在 macOS 桌面会话中单独运行，均不读取真实屏幕或通用剪贴板。

- `scripts/check-hotkeys.sh` 会短暂占用 ⌘⇧G、⌘⇧H、⌘⇧K、⌘⇧L、⌘⌥J 和 F6。其他应用占用这些按键时可能失败。
- `scripts/check-session.sh` 会打开临时窗口并自动退出。
- `scripts/check-menu-bar.sh` 使用独立偏好域，短暂显示临时菜单栏图标，通过系统重新打开临时应用。
- `scripts/check-focus.sh background` 和 `scripts/check-focus.sh foreground` 可对照前后台启动时的焦点和纹理回收。本轮未重跑焦点探针。

## 已知边界

- 窗口候选按屏裁切。单击跨屏窗口可能只选中一侧，可手动拖动框选。接缝两侧都有候选时优先使用先枚举到的屏幕。窄于 460 pt 的副屏可能裁切工具栏。
- 恢复旧贴图时避免主动抢焦点，可能需要点选目标贴图后才能复制。文字位图尾部可能留有透明命中区。
- 快速保存文件默认仅本人可读写。不支持独占改名的文件系统可能保存失败。强制终止进程可能留下隐藏临时文件。
- 大量标注拖动、长斜线绘制和高分辨率跨屏合成尚未做性能对照。此前的内存采样和双击复制实测见[分阶段记录](archive/native-validation.md)，本轮未重新测量。
