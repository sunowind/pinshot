# 原生验证记录（P5–P8）

> 已归档于 2026-12-29。保留当时的计划、命令和结果，部分入口已移除。当前使用方式见 [README](../../README.md)，未完成事项见[验收计划](../roadmap.md)。

2026-12-29 · Apple Silicon，macOS 27.3.1，Xcode 27.3，Blood 0.0.26 · 按时间顺序追加，最新结论见文末

## 工具链与原生桥接

发行包 SHA-256 与[调研记录](technical-research.md)一致。编译器报告 `0.0.26 (#26b18274, store vintage #33f2e756)`。在临时目录执行 `blood new pinshot`，生成的示例通过 check、test、run、lint、build。另用临时 Blood 程序通过 extern service 调用 Objective-C，链接 AppKit 和 ScreenCaptureKit，主线程查询单帧截图方法成功。未调用截图方法。

## A2、A3、A4 的窗口焦点前置实验

运行 `scripts/check-focus.sh`。脚本构建并本地临时签名 FocusProbe.app，使用 `open -g -n -W` 启动，约六秒后自动退出。测试期间会显示空白面板。程序只读取自身窗口状态，不发全局按键。脚本检查完成标记，因为 open 可能在子进程断言失败后仍返回成功。

| 动作 | 观察结果 |
| --- | --- |
| 依次显示 A、B、C，隐藏 A、B | C 成为键盘目标 |
| 通过 Blood 的 set_visible(true) 先恢复 A 再恢复 B | B 抢到焦点，直接复制可能复制错图 |
| 重新选择 C，再隐藏 A、B，通过 blood_mac_nswindow 和 orderFrontRegardless 恢复 | 两次后台启动都保持 C 为键盘目标 |
| 显式置顶动作最后再显示 C | 两次后台启动均通过键盘目标断言 |
| 前台启动（去掉 -g） | 两次都曾出现没有键盘目标。分别在被动恢复后、重新选择 C 后丢失焦点，仍需单独验证前台启动与切换应用 |

建议用被动恢复处理旧贴图。只有用户主动置顶才最后显示新图。不要持续强制夺回键盘。以上测的是 AppKit 的 isKeyWindow，尚未证明物理键盘事件、输入法或其他应用的复制行为。多显示器、全屏和跨桌面待测。

## 内存前置实验

用 [FocusProbe](../../spikes/focus/main.blood) 实测本进程 task_vm_info.phys_footprint。每个采样点运行约 250 ms 事件循环后读取一次。以下为两次后台启动结果，单位 MiB。空面板均为 320 × 200 点。纹理测试共用一份 1920 × 1080 RGBA8 源缓冲，每个窗口独立上传一份纹理，不绘制完整 UI。

| 场景 | 第一次 | 第二次 |
| --- | ---: | ---: |
| 一个隐藏面板 | 14.34 | 14.22 |
| 一个可见空面板 | 15.19 | 15.20 |
| 三个可见空面板 | 16.69 | 16.72 |
| 三个面板和源缓冲 | 25.99 | 25.67 |
| 上传一份纹理 | 34.08 | 33.77 |
| 上传三份纹理 | 50.31 | 50.00 |
| 释放两份并关闭对应窗口 | 34.84 | 34.50 |
| 额外创建、上传、释放并关闭一个隐藏窗口，第 1 轮 | 35.34 | 34.91 |
| 同上，第 10 轮 | 35.36 | 34.94 |
| 最后一张关闭，进程退出前 | 27.61 | 27.19 |

单份纹理增量约 8.1 MiB，符合像素量级。短测中未见按每轮一张图的速度累积。最后一次采样仍含运行库和缓存，无法推断长期常驻开销。不同图片的独立源缓冲、实际渲染、PNG 编码峰值以及截图编辑层需要另测。尚未与 macshot 在相同条件下对照。

## 两张测试图的应用验证

两个 Pi 分别交付窗口和剪贴板原型，整合后共享根工作区和一份依赖锁。用 [构建脚本](../../scripts/build.sh) 生成 Pinshot.app，已通过 plist 校验和本机 ad hoc 签名检查。工作区 check、lint、test 和原生构建通过，13 个自动测试包含模拟按键与双击、缩放、PNG 透明通道、无图、损坏输入、读写错误、复制重试和负坐标屏幕居中。

另在临时测试构建中用 Host.Memory 替换真实剪贴板，向本进程的 AppKit 事件队列投递 ⌘C、Esc、⌘C、Esc。首张直接收到复制键，关闭后剩余面板没有自动获得焦点，测试程序先选中它再发第二次复制。得到两份不同的 PNG，最后一个窗口关闭后正常退出。此实验未模拟跨应用键盘操作。系统剪贴板写入失败也无法保证原内容仍在。

使用 `open -g -n build/Pinshot.app` 启动正式接线的测试程序，显示 160 × 100、120 × 120 两张生成图片。启动约一秒后开始测量，一次运行，每秒采样一次，共五次。使用 `clang -Wall -Wextra -Werror scripts/measure.c -o build/measure` 构建，然后运行 `build/measure PID`。脚本采用 proc_pid_rusage，CPU 以单核为 100%。

- 进程物理占用依次为 32.67、28.20、28.20、28.20、28.16 MiB。
- RSS 为 81.94–81.98 MiB，CPU 为 1.04%–1.29%。尚需定位静止窗口下的 CPU 消耗。
- 合并工作区后重跑焦点实验，后台启动通过，三份纹理时 49.89 MiB，第 1 轮至第 10 轮从 34.86 增至 34.89 MiB。

这些结果仅覆盖短时间打开两张小图。未使用真实剪贴板、未做多屏与全屏验收，拖动与缩放手感待人工体验。尚无截图、标注、常驻热键、重复命令转发或 Tinycast 集成。下一步先排查前台启动焦点，再以真实屏幕捕获和固定样图并行验证编辑体验。

## 前后台焦点复查与固定样图

在被动恢复后增加对 C 仍为键盘目标的直接断言，逐步记录本应用的 `NSApp.isActive`。分别运行一次 `scripts/check-focus.sh foreground` 和 `scripts/check-focus.sh background`，两次都完成。普通恢复后 B 获得焦点，被动恢复后 C 保持焦点，最后显示 C 后仍为 C。两次在上述采样点均为 `active=1`，所以 `open -g` 不能代替切到其他应用的测试。此次未复现之前的前台丢焦，原因仍未确定。探针没有更改产品窗口的激活策略。

`--sample` 从 640 × 400 生成图裁出 480 × 280 像素，在选区内画 6 像素红框，按 240 × 140 点置顶。用 `ui.desktop.Host.Memory` 验证置顶和缩放不写入剪贴板，发出复制意图后解码 PNG，核对原尺寸、边框和内部像素。非整数比例回归覆盖 30 像素对应 22 点时恰好落在中线和右边界的选区。整合后 27 项测试通过。直接运行 `build/Pinshot.app/Contents/MacOS/Pinshot --sample`，确认进程存活两秒后终止该测试进程，未验收显示效果和实体按键。

下一步用固定图接入鼠标框选和原位画框，再对接单帧捕获，验证取消、权限拒绝和旧图恢复。本轮未抓屏、未操作通用剪贴板。

## 生成图交互编辑器

`--edit` 用 1440 × 880 像素生成图模拟 720 × 440 点的单屏静帧。鼠标坐标取整到逻辑点，红框向内画 3 点。预览通过 Blood Canvas 叠加，导出从原始帧裁剪，按选区偏移合成标注。置顶按 AppKit 左下原点换算位置。现有贴图窗口最小尺寸为 24 × 24 点，极小选区的显示需要另验。

用临时工作副本将入口切到 `ui.desktop.Host.Memory`，直接启动测试二进制 `./Probe --edit`。在本进程 AppKit 事件队列投递鼠标和键盘事件，各跑一次。

- 从 (30, 40) 拖至 (430, 240)，再从 (50, 60) 画到 (140, 120)。点击置顶后键盘目标从编辑器切到 400 × 200 点的贴图，直接发 ⌘C，再发 Esc 退出。
- 同样框选，按下空格向右下各移动 20 点，松开空格，从 (70, 80) 画到 (160, 140)，按 ⌘C 退出。

两次都只收到一份 PNG，解码为 800 × 400，选区内 (40, 40) 像素命中红框。临时事件注入未进入产品。模拟场景另验撤销重做、按钮位置、取消、复制失败重试及无标注时的完整像素。未使用通用剪贴板、抓屏或申请权限。尚未人工验收手感、预览显示、实体键盘、跨应用焦点及多屏行为。

下一步将静帧来源接到单屏捕获，覆盖旧贴图隐藏恢复、取消和拒绝授权。箭头、文字及输入法仍待验证。

## 单屏入口与再次截图探针

临时副本中用 720 × 440 的生成图替换系统捕获，使用 `ui.desktop.Host.Memory`，直接启动 `./Probe`。向本进程投递 AppKit 事件，从两张测试贴图按 ⌘N，按窗口可见数、键盘目标和窗口尺寸检查以下路径。

- 框选、画框、置顶时，可见面板由两张变为一个编辑器，再变为三张贴图。新贴图为 400 × 200 点，收到键盘焦点。
- Esc 取消时，可见面板由两个变为一个，再恢复为两个。
- 让捕获接口直接返回空结果，两个旧面板均恢复可见。此项模拟捕获失败，未触发系统权限请求。

上述探针未提交，未访问通用剪贴板或真实屏幕。取消和失败后未观察到本进程的键盘目标，不据此推断其他应用的焦点。尚需人工验证系统授权、真实截帧方向与色彩、菜单栏和 Dock 边缘、多屏原点、全屏空间和跨应用焦点。

另在隔离副本中把原生采集函数替换为生成的 720 × 440 蓝色 CGImage，保留原生句柄、RGBA 转换和 Blood 数据传递，改用内存剪贴板。运行 `./Probe --capture`，框选、画框、置顶、直接 ⌘C 后 Esc。解码 PNG 为 400 × 200，蓝色背景和 (20, 20) 的红框像素符合预期。正式门禁另用 2 × 2 生成图检查行序、颜色分量、去预乘与短缓冲拒绝，58 项 Blood 测试通过。

系统采集仅在显式请求时调用。鼠标未命中显示器时停止，按 AppKit 逻辑尺寸与 backing scale 计算像素，单帧上限为 67,108,864 像素。枚举与截图共用 5 秒等待预算，等待期间主线程同步阻塞，权限交互另计。独立静态复核未发现额外阻塞项。真实系统截帧尚未运行。

## 单行文字与标注样式（2026-12-29）

- 在生成图与内存剪贴板上，用 Blood 场景事件输入拼音预编辑、提交「中文」、⌘C、回车确认文字，再按回车复制。解码 PNG 检查文字像素。另测样式切换、撤销重做、透明度合成、裁剪与纹理坐标。Blood 布局会把负内边距归零，因此选区左上角越过文字时，预览从原文字位图裁出可见起点，导出仍使用原位图。
- 临时副本以 `./Probe --edit` 启动，使用内存剪贴板。给本进程的 AppKit 窗口发送框选和文字工具点击事件，用 `NSTextInputClient` 注入预编辑与中文提交，再发送两次回车。选区 400 × 200 点，2× 合成图中检测到 397 个纯红文字像素。部分运行没有键盘目标或中途失焦，事件未送达并超时。追加拖动左上角的原生鼠标探针未稳定建立选区。改用生成图直接设置编辑状态，验证原生纹理起点从 (60, 70) 裁到 (65, 75)，重复同步不重传，扩大范围后恢复原位。
- 独立进程用临时程序名写入并重新读出样式编号 29，然后移除该偏好。产品只向用户偏好写入样式编号。36 种组合均通过编码往返测试。完整门禁通过 69 项 Blood 测试、CoreText 与屏幕转换生成图检查、应用构建和临时签名验证。
- 本轮未访问真实屏幕和通用剪贴板，未人工验证实际输入法候选窗、实体按键、跨应用焦点及视觉效果。文字限定单行、4096 个 UTF-8 字节，位图宽度最多 8192 像素，超出画布部分截断。编辑器最小显示区域为 468 × 120 点。
- 重复启动仍为独立进程。Blood 的重开事件只表示是否有可见窗口，无法识别本次请求或调用来源。下一步先验证请求来源与忙碌、退出时的行为，再接入跨进程命令。

## PNG 保存（2026-12-29）

- 通过 Blood 场景事件在生成图上框选、画框、点保存，模拟取消和对话框错误后再按 ⌘S。用 `ui.desktop.Host.Memory` 和 `std.sys.MemFs` 验证草稿保留、800 × 400 像素的 PNG 和红框位置。贴图测试将第二张图缩小到 25%，保存后逐字节比对原图像素，确认只弹一次对话框且无剪贴板写入。
- 保存调用 `ui.desktop.save_file`，仅对返回的路径执行 `std.sys.Fs.write_atomic`。内存测试覆盖替换目标、保留同目录其他文件、取消、无效像素及写入失败。未通过真实系统保存面板写文件，面板层级、覆盖确认、取消后的键盘焦点和受限目录行为仍待人工验证。
- 工具栏改为 11 个 41 点宽的按钮，编辑器最小显示区域为 459 × 120 点。
- 贴图最小为 24 × 24 点，Blood 窗口内菜单会被裁切，因此右键使用 AppKit 原生菜单。模拟右键事件和菜单返回值，检查取消、复制、另存为、恢复初始显示尺寸及关闭的目标窗口。生成图与 2× 剪贴板样图恢复尺寸后中心不变。未人工验证菜单弹出、Esc 关闭菜单或跨应用焦点。

## 启动参数与重复调用（2026-12-29）

- 在仓库根运行 `scripts/verify.sh`。93 项 Blood 测试通过（本次执行 37 项，缓存 56 项），原生离线检查、构建、plist 和临时签名校验通过。直接运行打包后的可执行文件，`--help` 返回 0，未知参数返回 64。组合参数通过 `std.sys.Env.Test` 验证，未触发真实截图或读取通用剪贴板。
- 单独运行 `spikes/launch/self-test.sh`。在独立临时目录启动一个 Unix 域套接字服务端，依次由新进程发送模拟命令。三次 Capture 和两次 PinClipboard 收到同一 PID 的连续回执。未知命令和同一用户在另一条路径运行的程序副本均被拒绝，未消耗序号。SIGTERM 后服务端正常退出并移除套接字。
- `PATH="$PWD/.local-tools:$PATH" blood --frozen test pkg/launch` 验证独立的请求状态机。活动截图期间再次截图复用同一 ID，其他请求按序等待，暂设最多 8 个等待位，满时明确拒绝。旧 ID 无法结束新请求。最后一张贴图关闭后仍有请求则继续处理，命令模式空闲后退出，独立模式模拟十轮开关后仍可接收请求。这些断言只覆盖状态变化，未测窗口资源或 CPU。

应用仍按进程独立运行。探针只核对用户、进程 ID 和可执行路径，无法证明代码签名或用户意图，也未验证调用端对服务端的信任。它只操作计数器，不能直接用于授权截图或读取剪贴板。

下一步在生成图和内存剪贴板上联调两个事件循环。贴图与编辑器当前各用一个 `LastWindowClosed` Runner，需验证编辑期间能接收命令、关闭末窗与新请求同时发生时不丢请求，以及并发冷启动和异常退出后的接管。接入真实能力前还需确定调用来源校验方式。Tinycast、全局热键、模式切换及签名重建后的授权状态均未验证。

## 并发启动与编辑中关闭末窗（2026-12-29）

- 连续运行五次 `spikes/launch/self-test.sh` 均通过。每轮在私有临时目录并发启动四个服务端，一个取得文件锁，另外三个返回 3。再启动竞争者后，原套接字的设备号、inode 和服务端 PID 不变。强制终止持锁进程后，新进程接管遗留套接字，计数从头开始。把套接字替换为普通文件，退出清理和下次启动均保留该文件。锁文件随测试目录清理。此实验假定目录由探针独占，未验证恶意路径替换或崩溃前未完成命令的恢复。
- 在 macOS 桌面运行 `scripts/check-session.sh`。贴图 Runner 使用 `.Explicit`，编辑器使用 `.LastWindowClosed`。两个原生窗口使用生成图，在两次编辑器更新之间注入重复截图和剪贴板贴图请求。重复截图复用请求 ID，关闭末张旧贴图后窗口数归零，编辑器选区保持。取消后取出排队请求，用内存剪贴板的 96 × 64 图重新开窗并核对像素。关闭新图后满足退出条件，显式退出成功。关闭和取消由代码驱动，未验证实体按键、焦点或跨进程送达。
- 产品的再次截图路径已改用单调递增的贴图 ID。离线测试覆盖关闭后延迟到达的复制、保存、缩放、拖动和关闭事件。`scripts/verify.sh` 通过 97 项 Blood 测试（41 项执行，56 项缓存），lint 无告警，原生离线检查、打包和临时签名验证通过。

产品仍使用独立进程。下一步需在生成图环境把跨进程输入接到两个 Runner，验证退出和接收请求之间的竞态，再决定真实桌面操作的调用方校验策略。

## 跨进程命令、全局快捷键、模式切换与 Tinycast（2026-12-29）

- `scripts/verify.sh` 通过 111 项 Blood 测试（45 项执行，66 项缓存），`check`、`lint`（0 项告警）、`check-screen`、`check-text`、`spikes/launch/self-test.sh`、`scripts/check-launch.sh`、`pkg/hotkey/check-native-stub.sh`、应用构建、plist、临时签名以及打包后 `--help`/未知参数检查。`integrations/tinycast/verify.sh` 单独运行；它依赖相邻只读仓库 `../tinycast-extensions`，不纳入默认门禁。
- `scripts/check-launch.sh` 用真实 socket 编译并运行两段检查：`check-handoff` 验证客户端已连接但只发送半条命令时，服务端 `stop_idle` 不会让事件循环退出；`launch_selftest` 覆盖固定命令送达、拒绝未知命令和另一路径的同 UID 副本、超时不重放、崩溃接管、并发冷启动、路径占用与对端校验。所有连接均使用隔离临时目录，未启动原生窗口或访问通用剪贴板。
- 在 macOS 桌面运行 `scripts/check-session.sh`：由 `pinshot.probe.main` 编译的探针在独立目录启动一个原生窗口进程，三个新进程依次发出截图、重复截图和剪贴板贴图请求。输出确认 `READY -> capture -> EDITOR -> repeat -> CLOSED -> clipboard -> PIN`，主进程退出码为 0；另一路径的副本被拒绝。探针使用生成图和内存剪贴板，编辑器在最后一张旧贴图关闭后仍接收排队命令，取消后按内存图像重新开窗并核对像素。关闭与取消由代码驱动，未验证实体按键和真实屏幕捕获。
- 运行 `scripts/check-hotkeys.sh` 通过真实 Carbon 注册探针：短暂注册 ⌘⇧G/H 和 ⌘⇧K 冲突占用，直接向本进程投递事件验证长按重复抑制、冲突回退保留旧配置、角色互换后映射更新以及 `disable` 释放。最终输出 `ok: Carbon hotkeys, repeat suppression, conflict rollback, swap and release`。探针不发送系统键盘事件；`pkg/hotkey/check-native-stub.sh` 另用假 Carbon 头文件离线编译真实 `native.m` 验证状态机。
- 在隔离临时副本中替换产品入口的 launch 目录和模式偏好 suite 后运行模式切换：以 `--standalone G H` 启动的进程注册真实快捷键并保存 `18248`，随后另一进程执行 `--command`，保存变为 `-18248`，主进程释放快捷键并以状态 0 退出；再以 `--standalone K L` 保存 `19276`，`--command` 后保存 `-19276` 并退出。此实验覆盖 `pinshot.main` 的真实 Carbon 启用/释放、跨进程模式切换、偏好符号持久化与命令模式空闲退出，未验证系统层全局按键触发。
- `integrations/tinycast/verify.sh` 通过：4 项 Swift 单元测试、bundle/manifest/图标/绑定路径检查，以及伪 `open` 下的协议与命令检查（固定 argv、额外参数不透传、stdio 隔离、失败 toast、缺少绑定路径和未知命令）。`integrations/tinycast/build.sh` 生成 `build/pinshot.tcext`，绑定路径资源指向 `/Users/jianxiao/Project/personal/tools/pinshot/build/Pinshot.app`。未安装到 Tinycast 宿主，未在真实宿主内测协议握手和冷启动延迟，也不读取系统剪贴板或启动真实截图。

仍需人工或系统授权验收：系统级实体快捷键触发、真实屏幕录制授权与画面、真实通用剪贴板、Tinycast 宿主安装与加载、签名重建后的授权状态，以及独立模式长时间空闲的 CPU/内存。`scripts/check-session.sh` 和 `scripts/check-hotkeys.sh` 为显式桌面探针，默认门禁只运行离线检查。

## 真实应用 bundle 模式偏好修复（2026-12-29）

- 直接运行 `build/Pinshot.app/Contents/MacOS/Pinshot` 时，Foundation 警告不能使用应用自身 bundle 标识 `local.pinshot` 作为 `NSUserDefaults` suite 名。实际执行 `--standalone G H`、`--command` 后 `defaults read local.pinshot` 仍返回 `Domain not found`，说明此前隔离测试改掉 suite 名后掩盖了模式偏好无法持久化的问题。
- `pinshot/styles.m` 的模式偏好改用 `NSUserDefaults.standardUserDefaults`，与 CLI 和 Launch Services 共用的 bundle 偏好域一致。直接验证实际构建的应用：`--standalone G H` 后 `PinshotLaunchKeysV1 = 18248` 且无警告，另一进程执行 `--command` 后变为 `-18248`，主进程退出 0，套接字清理完成。
- 新增 `scripts/check-mode-prefs.sh`：将 `pinshot/styles.m` 与 `scripts/check-mode-prefs.m` 编入临时真实 `.app` bundle，使用唯一 `CFBundleIdentifier`，验证初始值 0、正值 `18248` 和负值 `-18248` 的跨进程写入与重读、`defaults` 域内持久化值以及无 stderr 警告。测试不读取或修改实际 `local.pinshot` 域，运行时清理临时域与文件。
- `scripts/verify.sh` 加入该检查并通过：111 项 Blood 测试、`check`、`lint`（0 项告警）、原生离线检查、launch IPC、真实 bundle 模式偏好、hotkey stub、应用构建与启动参数检查全部通过。

## 内存与性能分阶段优化：阶段 A + B0 探针 + 阶段 B（2026-12-29）

### 优化前基线（运行中 `/Applications/Pinshot.app`，PID `93869`）

- 截图并回到空闲后常驻 `phys_footprint` **93.14 MiB**（峰值 **432.3 MiB**，RSS 266.4 MiB），空闲 CPU **0.39%–0.81%**。
- 根因分布：`Malloc Large (empty)` 46.3 MiB（macOS 27.3.1 xzone/libmalloc 释放整屏 29.5 MiB、裁剪 6.16 MiB、`encode_rgba_png` 冗余复制 6.16 MiB 与纯 Blood PNG 滤波缓冲 4.9 MiB 后不归还内核）；`DefaultMallocZone` 33.5 MiB（含 19.1 MiB 堆碎片，由单进程首次拉入 `ScreenCaptureKit`/`CoreML`/`Vision`/`Metal`/`SwiftUI` 造成）；工具栏 `frost: 0.85` 触发每帧 6-pass 全屏模糊与 2 张全屏分辨率模糊纹理（~60 MiB 峰值）；`set_idle_wait_ms(50)` 导致 20 Hz 空闲轮询。

### 阶段 A：单进程定点优化（提交 `9d952f4`）

- **A1（移除编辑器全屏模糊）**：去掉 [editor_view.blood](../../pinshot/editor_view.blood) 工具栏 `frost: 0.85` 与 `glass: .Surface`，保留深色半透明底色、1pt 描边与投影，消除 2 × 全屏模糊纹理峰值与每帧 6-pass 模糊。
- **A2（`mmap` 抓帧 + `ImageIO` 原生 PNG 编码）**：
  - [pkg/capture/screen.m](../../pkg/capture/screen.m) 将 `CGImageRef` 直接光栅化至匿名 `mmap` 并当场 `CGImageRelease`，提供 `pinshot_screen_upload_external`（零拷贝直传 Blood Metal 外部纹理）、`pinshot_screen_crop_rgba` 与 `pinshot_screen_snap_edge`，退出编辑器时 `munmap` 立即归还内核。`scripts/check-screen.m` 离线实测 `mmap`/`munmap` 释放后 `phys_footprint` 回落及裁剪/边缘吸附一致性通过。
  - [pkg/pinclip/png_native.m](../../pkg/pinclip/png_native.m) 新增基于 Apple `ImageIO`（`CGImageDestinationCreateWithDataConsumer` + 可增长 `mmap` 缓冲）的直通 RGBA8/RGB8 编码器，消除 `encode_rgba_png` 冗余整块复制与纯 Blood PNG 大块滤波缓冲。`scripts/check-png.m` 验证不透明、半透明、1×1、奇数尺寸与 1600×900 往返逐像素一致。
- **A3（事件驱动唤醒）**：[pkg/desktop_ui/native.m](../../pkg/desktop_ui/native.m) 导出 `pinshot_ui_post_wakeup()`，由热键（[pkg/hotkey/native.m](../../pkg/hotkey/native.m)）、托盘/设置事件与 [pkg/launch/launch_native.c](../../pkg/launch/launch_native.c) 的私有串行 GCD 读监听源统一投递 `NSEventTypeApplicationDefined` 唤醒哨兵；主循环与编辑器默认 `set_idle_wait_ms(2000)`，延时倒计时期间动态切回 `50` ms，空闲 0 贴图时跳过 `sync_pinch` 分配。

### 阶段 B0 决策闸门实测（同二进制常驻壳 vs 弱链接 vs 拉起耗时）

在 macOS 27.3.1（arm64）下使用独立临时探针（各 5 轮，1.5s RunLoop，不触碰真实截屏与剪贴板）实测：

| 方案 | 含 `NSStatusItem` `phys_footprint` 中位（范围） | 无 `NSStatusItem` `phys_footprint` 中位 |
| --- | ---: | ---: |
| V1 最小链接（AppKit/Foundation/Carbon/CG/SM） | **10.92 MiB**（10.91–11.03） | 6.14 MiB |
| V2 同二进制全框架强链接（含 SCK/Metal/ImageIO 等） | **10.97 MiB**（10.89–11.00） | 6.03 MiB |
| V3 同二进制弱链接 SCK/Metal | **10.94 MiB**（10.84–10.95） | 6.13 MiB |

- `posix_spawn` 拉起 V2 全框架二进制（12 轮汇总）：进入 `main()` 中位 **6.14 ms**（4.59–10.91 ms）；`[NSApplication sharedApplication]` + `MTLCreateSystemDefaultDevice()` 就绪中位 **42.72 ms**（40.69–65.06 ms）；打包 `Pinshot --help` 热缓存退出中位 **5.40 ms**（首次冷页缓存 492.3 ms）。
- 结论：同二进制强链接常驻壳即可稳定在 **~11 MiB**（远低于 15 MiB 闸门），无需 `-weak_framework` 或拆分双二进制，完整保留 `local.pinshot` 签名与 TCC 屏幕录制权限归属。

### 阶段 B：常驻壳与短保活 Worker 分离

- **角色拆分**：独立常驻模式进入轻量 `run_shell`（[pinshot/main.blood](../../pinshot/main.blood)），仅通过 [pkg/desktop_ui/native.m](../../pkg/desktop_ui/native.m) 的 `pinshot_ui_app_wait` 在原生 AppKit RunLoop 阻塞等待，不初始化 `ui.app.Runner`、Metal、ScreenCaptureKit 或偏好窗；按需通过 [pkg/launch/worker_native.c](../../pkg/launch/worker_native.c) `posix_spawn` 拉起同可执行文件 `--worker` 执行截图、编辑、贴图、剪贴板、保存与偏好设置窗。
- **Shell 进一步瘦身（24.4 MiB → 13.1 MiB）**：实机观察发现 `NSVisualEffectView` + SF Symbols Toast 与启动期预构建托盘菜单会把 `AGXMetalG17X`、`CoreGlyphs`/`CoreSVG` 与 15 MiB `Malloc Small` 带入常驻壳（`phys_footprint` 24.4 MiB）。改为 `menuWillOpen:` 懒构建菜单 + 纯 CoreGraphics `drawRect:` 胶囊 Toast 后，独立探针实测 `tray_sync` 后 **`11.25 MiB`**、Toast 展示中 **`13.24 MiB`**、Toast 关闭后 **`13.14 MiB`**（峰值 `13.45 MiB`）。
- **2 秒热保活与自动回收**：由于 B0 实测 Worker 进程冷启动至 Metal 就绪仅 ~42 ms，默认空闲回收窗口由 20 秒缩短至 **2 秒**（`DEFAULT_WORKER_IDLE_MS = 2000`，仍支持 `--idle-ms` 覆盖），且 `edit_loop` 退出前显式解绑外部纹理与预览纹理。Worker 在 0 贴图 ∧ 无编辑会话 ∧ 无排队命令 ∧ 偏好窗已关闭（`pinshot_ui_settings_is_open() == 0`）后 2 秒内即优雅退出，避免刚完成复制后在活动监视器里滞留 ~120 MiB 进程。
- **自动化验证与实测结果**：
  - `spikes/launch/worker-self-test.sh`：通过冷启动排队与重复 Capture 合并、存活复用、双向 `ctrl.sock` RPC（快捷键冲突回传/Toast/偏好同步）、`SIGKILL` 崩溃自愈与优雅关停。
  - `scripts/check-shell-worker.sh`：在隔离临时目录运行打包 `build/Pinshot.app/Contents/MacOS/Pinshot --worker --idle-ms 600`，确认创建 `worker.sock`、拒绝非同可执行文件调用方（`ERR unauthorized`）、空闲超时后退出码 `0` 并清理套接字。
  - `build/measure` 实测打包 `Pinshot --worker --idle-ms 6200`（5 样本，无窗口打开）：`phys_footprint` **2.73 MiB**，RSS **10.75 MiB**，空闲 CPU **0.00%–0.01%**，到期退出码 `0`。
  - `scripts/verify.sh`（168 项 Blood 测试，含编辑器双击复制关闭与工具栏/手柄保护测试、0 lint 告警、全部原生离线检查与打包签名）、`integrations/tinycast/verify.sh` 与 `scripts/check-session.sh` 全部通过。
- **真机实测与未覆盖项**：
  - 已在当前 Mac（Apple Silicon、`3456×2234` Retina、macOS 27.3.1）实测确认：选区/标注后双击选区内部可直接复制并关闭，Worker 在空闲 2 秒后退出归还内存，常驻壳恢复轻量占用。
  - 待人工验收项：使用 `scripts/install.sh` 覆盖安装到 `/Applications/Pinshot.app` 后的 TCC 屏幕录制授权延续性、跨多屏/全屏空间贴图行为以及日常连续使用一周稳定性。

## 热键探针同步、M2 增强批与 M4 多屏纯算法核心（2026-12-29）

- **热键探针修复（`d9751de`）**：将 [scripts/check-hotkeys.m](../../scripts/check-hotkeys.m) 的合成 Carbon 事件 ID 同步为 `pkg/hotkey/native.m` 的 32 位打包 `KeySpec`，并补充 `pinshot_hotkey_enable_spec`（`⌘⌥J`、`F6`、幂等注册、重复抑制、角色互换与注销后第三方重注册校验）。`scripts/check-hotkeys.sh` 实测通过：`ok: Carbon hotkeys, repeat suppression, conflict rollback, swap, spec API and release`。
- **M2 增强批核心（`5b4b829`）**：在 `pkg/edit/` 新增 `highlight.blood`（行区间并集一次压暗，插入 `脱敏 → 高亮并集 → 矢量/文字/放大镜` 三层渲染与命中顺序）、`loupe.blood`（单圆/双圆 2× 放大镜，局部缓冲防原位污染，源偏移压缩至 `Mark.group` 守住 64B Copy 结构体上限）与 `eyedropper.blood`（像素采样、`#RRGGBB` / `rgb(...)` 与局部网格），新增 10 项离线单测。
- **M4 多屏核心（`ecde64c`）**：在 `pkg/capture/` 新增 `multiscreen.blood` 与 `multiscreen_tests.blood`，覆盖 AppKit 左下 ↔ 顶左虚拟画布双向换算（含负坐标左/下副屏）、指针屏优先排序、多屏窗口投影、混用 1×/2× 跨屏选区裁剪拼接与 32×32 网格欠绘制帧检测，新增 9 项离线单测。
- **整合验证**：`scripts/verify.sh && scripts/check-hotkeys.sh` 全绿通过（**187** 项 Blood 测试全部通过、0 lint 告警、全部原生离线检查、应用打包临时签名与真实 Carbon 热键探针通过）。尚未接入 `pinshot/` 编辑器 UI 按钮、取色 HUD 及 `pkg/capture/screen.m` 多屏原生捕获。

## 原生桌面 UI 精修、M2 增强批编辑器接线与单测扩充（2026-12-29）

- **原生桌面 UI 精修（`pkg/desktop_ui/`）**：
  - 重构 `PinshotSettingsController`：按分页自然高度平滑动画缩放窗口（保持左上角锚定）并同步窗口标题，改用 `NSSwitch` 分组行卡片与内缩分隔线；快捷键页升级高亮录制按钮与两列快捷键速查表；标注默认页改为 4 色圆形色板 + 线宽/字号/脱敏方式/脱敏强度 `NSSegmentedControl` 与一键恢复默认偏好；精修关于分页与独立关于窗口，复制版本信息后触发 `TOAST_VERSION_COPIED` 提示。
  - 菜单栏托盘菜单使用 macOS 14+ 分组标题与 SF Symbols 整理层级，继续保持 `menuWillOpen:` 懒构建与纯 CoreGraphics `PinshotToastView`（无 `NSVisualEffectView` / Metal 层），守住常驻 Shell ~11–13 MiB 内存边界。
  - 新增 `pinshot_ui_copy_text`（UTF-8 校验写入剪贴板）与 `TOAST_COLOR_COPIED` / `TOAST_VERSION_COPIED`，新增无头原生辅助测试 [pkg/desktop_ui/check_native_tests.m](../../pkg/desktop_ui/check_native_tests.m) 纳入 `pkg/desktop_ui/check-native.sh` 离线门禁。
- **M2 增强批编辑器接线（`pinshot/editor*.blood`）**：
  - 工具栏扩展为 13 工具紧凑布局（452pt 宽，保持零全屏毛玻璃），接入聚光灯高亮（`H`，轻/中/强压暗）、放大镜（`G`，2×/3×/4×）与取色器（`I`，HEX/RGB 切换）；新增 3 个 18×18 矢量图标及 7×7 放大像素网格取色 HUD（98 三角形，稳低于 128 上限）；原生 `mmap` 截帧模式下按需仅经 `crop_rgba` 采样局部小块（≤196B，无整屏拷贝），点击通过 `desktop_ui.Native.copy_text` 复制色值并经 `show_toast` 提示。
- **贴图窗口精修与核心单测扩充（`pkg/{pin,pinclip,hotkey,launch,capture}/`）**：
  - 贴图右键菜单补齐 SF Symbols 图标与 `⌘0` 快捷键提示，面板新增 `⌘0`（重置缩放）、`⌘=`/`⌘+`/`⌘-`（键盘缩放）、`⌘W`（关闭）与 1pt 细边框对比，并过滤已关闭面板的陈旧右键事件。
  - 新增 34 项离线 Blood 单测与无头 `desktop_ui` 原生辅助单测，覆盖增强工具/取色 HUD、剪贴板文本复制、偏好位域编解码、贴图快捷键与负坐标拖动、PNG 边界与损坏输入、KeySpec 与队列边界以及选区/窗口/边缘吸附。
- **整合验证**：完整运行 `scripts/verify.sh` 全绿通过（**221** 项 Blood 测试全部通过、0 lint 告警、21 个 `desktop_ui` 导出符号与无头原生测试、所有 C/ObjC 离线检查、`Pinshot.app` 构建/plist/临时签名及 `--worker` 隔离验证全绿）。真机视觉效果（偏好设置窗动画、托盘分组菜单、取色 HUD 与贴图边框）仍待人工打开 `build/Pinshot.app` 实机目视验收。

## M4 多屏原生捕获桥接与编辑器多窗覆盖接线（2026-12-29）

- **原生多屏捕获桥与跨屏零拷贝封装（`pkg/capture/{screen.m,screen.blood,package.blood}`、`scripts/check-screen.m`）**：
  - `pkg/capture/screen.m` 新增 `PinshotScreenSet` 与 `pinshot_screens_{capture,free,status,count,display_handle,display_id}`、`pinshot_screen_is_underdrawn`（7 个新 FFI 符号已纳入 `pkg/capture/package.blood`）：枚举全部 1×/2× 显示器并按指针所在屏优先排序（未命中按曼哈顿距离最近），单次 `SCShareableContent` + 8 秒总预算串行 `SCScreenshotManager` 捕获，每屏光栅化至独立匿名 `mmap` 后立即释放 `CGImageRef`，命中 32×32 网格欠绘制时等待 40ms 重试 1 次，部分副屏失败保留已成功屏，单次 `CGWindowListCopyWindowInfo` 批量投影各屏可见窗口，退出时 `pinshot_screens_free` 一次性 `munmap` 归还全部屏缓冲。
  - `pkg/capture/screen.blood` 新增 `NativeDisplay`、`NativeScreenSet`、`capture_screens_native`、`release_screens_native`、`display_at_virtual_point`、`output_scale_for_native_area`、`crop_screens_native` / `crop_screens_native_at_scale`（单屏直接走 `crop_native`，跨屏仅逐屏裁交集子块拼合，无整屏拷贝）及 `snap_{select,resize}_screens_native`。
  - `scripts/check-screen.m` 新增离线检查：验证 `pinshot_screen_is_underdrawn`（空句柄、全透明、全黑、纯色平帧、边界极差 6/7 与正常卡片）、`PinshotScreenSet` 借用句柄/越界保护及双屏大尺寸匿名 `mmap` 经 `pinshot_screens_free` 批量释放后的 `phys_footprint` 回收。
- **多屏编辑器布局、每屏独立覆盖窗与跨屏交互（`pinshot/{multiscreen,editor,editor_view,annotation,main}.blood`）**：
  - 新增 `pinshot/multiscreen.blood` 与 6 组布局单测：实现覆盖窗路由、局部↔虚拟画布双向坐标投影、跨屏选区投影、不规则拼接死角空洞避让的工具栏/尺寸标签/取色 HUD 定位，以及跨屏与负 X/负 Y 副屏的 AppKit 贴图原点换算。
  - `pinshot/main.blood`、`pinshot/editor.blood`、`pinshot/editor_view.blood` 与 `pinshot/annotation.blood` 全面接入多屏捕获集合：每屏独立 `FloatingPanel` 覆盖窗并零拷贝上传各自 `mmap` 外部纹理；跨屏选区按相交覆盖窗切片上传离屏合成预览（含跨屏文字）；未标注前按选区所在屏动态同步 1×/2× 缩放，保证 1×/2× 混用导出像素一致；取色器按光标所在屏仅裁 7×7 局部 patch；全屏快捷截屏默认仅作用于指针所在主屏；保存对话框弹出前统一下调全部覆盖窗层级；结束/取消/失败后经 `defer capture.release_screens_native` 立即释放全部屏幕 `mmap`。
- **整合验证**：完整运行 `scripts/verify.sh` 全绿通过（**232** 项 Blood 测试全部通过、0 lint 告警、含欠绘制与多屏 `mmap` 释放验证的 `check-screen` 及全部原生离线检查、`Pinshot.app` 构建/plist/临时签名与 `--worker` 隔离验证全绿）。未覆盖项：真实多显示器（含 1×/2× 混用与负坐标副屏）的实体鼠标跨屏拖拽、全屏空间覆盖层级与 TCC 授权延续性仍待 P8 真机手工验收。

## 截图与贴图收尾审计（2026-12-29）

以 `71286bc` 为起点，10 个 Pi 只读审计分别覆盖工具栏、键鼠与文字、贴图、多屏、渲染、菜单设置、测试、代码维护、常驻进程和导出。快速保存另经独立只读复核，无阻塞意见。范围止于 M4。

### 已复现与处理

| 日常场景 | 结果与验证依据 |
| --- | --- |
| 全选后在工具栏附近操作 | 原先点分隔线能落下序号。现在整块工具栏拦截点击和取色，保留 452 pt 宽度，右侧「置顶」「复制」等宽。场景测试核对按钮和标签边界、双击与吸管行为。 |
| 框选后立刻钉图 | 编辑器 ⌘P 置顶，P 仍为画笔，文字输入期间不提交。工具栏取消直接退出，Esc 可先清除选中状态。右下角文字只移动输入框，标注保留点击位置。生成图经生产导出函数验证了中文像素、贴图位置、复制失败重试与剪贴板写入次数。 |
| 看着贴图写代码 | 缩放和 ⌘0 保持中心，拖动时更新落点。初始适配为 20% 的大图首次缩小时原先跳到 25%，现在最低可保持初始比例。关闭后失效的复制请求不再提示成功。 |
| 连续操作与多屏 | 截图方式跟随每个排队请求，避免后续命令把全屏改为区域或反向覆盖。历史仍可撤销或重做时保留像素比例。生成布局覆盖从 2× 回到 1× 后重做的标注位置。 |
| 保存到文件 | 快速保存失败抛出写入错误，普通保存取消安静返回。原生测试在临时目录预置 99 个重名文件，验证第 100 个另存、旧文件不变及改名失败后清理。仅在显式保存时创建同目录临时文件，独占改名最多尝试 1000 个名称。 |
| 菜单和偏好 | 区域截图与剪贴板贴图排到前两项，吸附与尺寸开关移入「选区选项」。快捷键表按复制、置顶、保存排序。补充菜单栏按钮、色板和键帽的辅助功能标签。 |

### 性能与维护

- 普通悬停从前往后命中即返回，按 Tab 切换时才构造候选列表。指针命中测试每次只定位一次工具栏，原先未命中时最多重复定位 21 次。
- 选区完全落在一块屏幕时直接上传合成图，跨屏部分相交时才切片。以 3840 × 2160 的 RGBA8 选区为例，单次预览少复制 33,177,600 字节。该值按像素数计算，未测进程峰值或帧率。已有输出请求时跳过预览重建。
- 移除冗余重做计数和未使用的布局包装函数。单屏和多屏复用快捷键与取色卡位置算法，全屏与区域保存共用写入结果处理。

### 本轮执行记录

- `scripts/verify.sh` 通过。Blood 0.0.26 检查通过，lint 零告警，241 项测试通过（165 项执行，76 项缓存）。原生离线检查、启动与 Worker 探针、打包及临时签名均通过。`codesign --verify --strict --verbose=2 build/Pinshot.app` 通过。
- `integrations/tinycast/verify.sh` 通过，含 4 项 Swift 测试、扩展包与协议检查。
- `scripts/check-session.sh` 用生成图、内存剪贴板和独立临时目录启动原生窗口，重复请求复用编辑会话，关闭末张贴图后仍能取消编辑、打开排队图片并正常退出。未读取真实屏幕或系统剪贴板，未触发隐私授权。
- 手动查看编辑器可用 `open -g -n build/Pinshot.app --args --edit`。此入口使用生成图，手动执行复制会写系统剪贴板。

### 保留的边界和待验证项

- **原生体验**。本轮未做视觉验收、VoiceOver 实听、真实热键录制、混合 DPI 跨屏拖动、全屏空间和 TCC 延续性验证。保持旧贴图被动恢复，避免抢走其他应用的 ⌘C。关闭或取消后可能需要点选目标贴图，重叠窗口的恢复顺序待验证。
- **多屏与标注**。窗口候选仍按屏裁切，跨屏窗口单击可能只选中一侧，可手动跨屏框选。接缝两侧都有吸附候选时仍优先枚举到的屏幕。窄于 460 pt 的副屏可能裁切工具栏。文字位图尾部可能留有透明命中区。
- **常驻与性能**。未复现模态面板期间同步 IPC 超时、Shell 异常退出后仍有贴图的 Worker 占用通道、命令模式带图切常驻时的内存变化。尚未对大量标注拖拽、长斜线栅格化和高分辨率跨屏合成做对照测量。
- **保存**。快速保存文件沿用临时文件的仅本人读写权限。外置盘或共享盘不支持独占改名时会提示失败。强制终止进程可能留下隐藏临时文件。未在这些文件系统或断电场景验证。
