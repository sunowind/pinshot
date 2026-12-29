# Pinshot 验证记录

2026-12-29 · Apple Silicon，macOS 27.3.1，Blood 0.0.26

## 0.1.5（构建 6）菜单栏图标与关于页

- 升版后 `scripts/verify.sh` 通过，lint 零告警，243 项 Blood 测试通过（189 项执行，54 项缓存）。应用构建、签名校验与 Worker 隔离检查通过。
- `scripts/install.sh --open` 从 0.1.4（构建 5）覆盖安装到 `/Applications/Pinshot.app`。安装后的版本、构建号和可执行文件与构建产物一致，严格签名校验通过，签名要求未变。新进程从安装目录启动并监听 `launch.sock` 和 `ctrl.sock`。
- [菜单栏探针](../scripts/check-menu-bar.m) 确认状态菜单和应用菜单都保留「偏好设置」，没有「关于」或「检查更新」项，设置工具栏仍有「关于」页。独立设置进程切换图标后，常驻进程能读到变化。隐藏后重新启动不创建图标，再次用 `open` 打开临时应用收到一次打开设置的事件，恢复图标后菜单仍可用。
- macOS 对临时应用输出了 `sandbox_extension_issue_file_to_process` 警告，探针断言均通过。安装后未实测图标开关、登录自启、实体快捷键、屏幕录制授权或界面显示。

## 0.1.4（构建 5）覆盖安装

- `scripts/verify.sh` 通过，lint 零告警，244 项 Blood 测试通过（190 项执行，54 项缓存）。
- 运行 `scripts/install.sh --open`，从 0.1.3（构建 4）覆盖安装到 `/Applications/Pinshot.app`。已安装的可执行文件与构建产物一致，版本和构建号正确，严格签名校验通过，签名要求与升级前一致。
- 新进程从安装目录启动，已监听 `launch.sock` 和 `ctrl.sock`。未触发真实截图，屏幕录制授权是否延续仍待确认。

## 0.1.3（构建 4）移除扩展后的验证

| 检查 | 结果与范围 |
| --- | --- |
| [启动单测](../pinshot/startup_tests.blood) | 16 项执行通过。新增 3 项，覆盖自定义快捷键成对恢复与无效配置回退、切换模式时的菜单栏显隐、全局快捷键分发与延时截图取消。 |
| [完整门禁](../scripts/verify.sh) | 检查通过，lint 零告警，Blood 测试 244 项通过（118 项执行，126 项缓存）。生成图、文字、PNG、跨进程命令、快捷键模拟、原生 UI 辅助函数、应用构建、签名和 Worker 隔离检查均通过。 |
| [偏好持久化](../scripts/check-mode-prefs.sh) | 临时应用使用独立偏好域，跨进程重读 F1 和 ⌥A。切换模式标记后两项仍保留。此检查已纳入完整门禁。 |
| [Carbon 探针](../scripts/check-hotkeys.sh) | 注册真实快捷键，向本进程投递合成事件。长按抑制、冲突回退、互换、注销与重新注册通过。未模拟系统键盘输入。 |
| [原生会话探针](../scripts/check-session.sh) | 在独立目录启动原生窗口，使用生成图和内存剪贴板。重复截图复用编辑会话，关闭末张贴图后仍可取消编辑、打开排队图片并正常退出。 |

未覆盖安装到系统应用目录、实体快捷键、真实屏幕捕获、通用剪贴板、录屏授权和界面目视验收。待验收场景统一列在[当前计划](roadmap.md)。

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
