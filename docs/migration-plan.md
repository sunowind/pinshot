# Pinshot 分阶段功能迁移计划（M0–M5）

2026-12-29 · 已定稿 · **M1–M4 全部核心与原生/UI 接线 + 原生桌面 UI 精修 + 性能瘦身（阶段 A/B）已完成** · 待进入 P8 日常试用，M5 按实际使用频率决定

在保持 Pinshot 轻量、低常驻占用与高可测性的前提下，以洁净室方式借鉴成熟 macOS 截图工具的交互设计、架构分层与纯算法逻辑，以 Blood 为主分阶段补齐标注编辑、高频工具与智能选区能力。

## 范围边界

### 明确不做（Out-of-Scope）
- 录屏与视频剪辑器（`AVFoundation` / `VideoToolbox` / `Speech` / `Camera` / `GIF`）
- 云端上传（Google Drive / S3 / imgbb）、Sparkle 自动更新、多国语言本地化
- 独立编辑器窗口、`.macshot` 工程文件、常驻历史图库、自动翻译
- 辅助功能（`AXUIElement`）控件级吸附（避免向用户申请辅助功能敏感权限）

### 工程与合规红线
1. **洁净室重写**：仅借鉴交互状态机、坐标约定与算法思路，按 Blood 值语义架构重写，不逐行翻译第三方源码。
2. **最小原生桥接**：Objective-C（`-fobjc-arc`）仅用于 Blood 确有缺口的系统能力（如 `CGWindowListCopyWindowInfo`、多屏 `ScreenCaptureKit`、可选 `Vision`），纯算法与状态机全部留在 `pkg/` 的 Blood 包中。
3. **测试与隐私护栏**：自动测试统一使用生成图与 `ui.desktop.Host.Memory`；严禁读写真实剪贴板、抓取真实屏幕、触发权限弹窗或记录用户截图/文字。
4. **守住既有契约**：保持贴图焦点被动恢复（`orderFrontRegardless`，不抢 `⌘C`）、退出清理链路、紧凑工具栏宽度与离线 `scripts/verify.sh` 门禁。

---

## 当前进度总览

| 阶段 / 批次 | 状态 | 关键成果与提交 |
| --- | --- | --- |
| M0 基线工程与离线门禁 | 已完成 | Blood `0.0.26` 锁定、单屏捕获、贴图、剪贴板、Tinycast 适配与 `scripts/verify.sh` |
| M1 标注数据模型与选择编辑 | 已完成 | 统一 `Mark`/命令式撤销重做、`Select` 移动/缩放/改样式/删除/微调、Space 拖拽平移（`84a24ea`） |
| M2（优先批）高频标注工具集 | 已完成 | 脱敏（马赛克/模糊/实心）、序号、画笔、荧光笔、椭圆、直线与离屏 RGBA8 预览（`53ce20c`） |
| M3 智能选区（窗口 + 边缘吸附） | 已完成 | 窗口悬停/单击吸附、`Tab` 切换、局部像素梯度边缘吸附与 `Option` 跳过（`6d06a62`） |
| 系统集成与 UI 打磨 | 已完成 | `/Applications` 安装脚本、标签页偏好设置窗、矢量图标工具栏与双击选区复制关闭（`ddb2fcf`、`557ce56`、`d2d6481`、`3f6c80b`） |
| 性能与内存优化（阶段 A + B） | 已完成 | 去全屏毛玻璃、`mmap` 零拷贝、ImageIO PNG、事件驱动唤醒、常驻壳（~11–13 MiB）+ 2 秒保活 Worker 分离（`9d952f4`、`382f3f1`、`3f6c80b`） |
| M2（增强批）高亮 / 放大镜 / 取色器 | 已完成 | `pkg/edit/{highlight,loupe,eyedropper}.blood` 核心算法（`5b4b829`）与 `pinshot/editor*.blood` 13 工具栏、矢量图标、7×7 取色 HUD、`copy_text` 剪贴板写入及 Toast 反馈全部接线完成 |
| M4 多屏捕获与跨屏选区 | 已完成 | `pkg/capture/{multiscreen,screen}.blood`、`pkg/capture/screen.m` 多屏串行捕获/欠绘制重试/批量 `mmap` 回收与零整屏拷贝跨屏裁剪，`pinshot/{multiscreen,editor*,main}.blood` 每屏独立覆盖窗、跨屏选区/标注/取色/工具栏空洞避让与负坐标贴图原点全部接线完成 |
| M5 滚动长截图 & 快速 OCR | 可选待定 | 按实际使用频率决定是否启动 |

---

## 基线现状（M0）

- **工具链**：Blood `0.0.26`（`workspace.blood` 锁定），`scripts/verify.sh` 覆盖 `check`/`lint`/`test`、离线 C/ObjC 检查与 `Pinshot.app` 打包签名。
- **Blood 语言与 UI 约束**：
  - 无 `dyn` trait object 与捕获型可存储闭包，工具扩展采用 tagged `enum` + `match` 静态派发与值语义历史命令栈。
  - `ui.canvas` 单画布存在 128 三角形上限；复杂像素/透明标注通过离屏 RGBA8 预览纹理与导出复用同一 `pkg/edit` 合成路径，保证预览与导出像素一致。
  - 工具栏需采用主条 + 按需二级选项条保持紧凑，控制编辑器最小显示宽度。

---

## 分阶段计划

### 首期启动（Phase 1）：`M1 → M2（优先批） → M3`

#### M1：标注数据模型与交互架构升级（纯 Blood，零新增 FFI）
- **状态**：已完成
- **目标**：把当前硬编码的矩形/箭头/文字升级为可扩展标注模型与工具分发架构，支持选中已有标注二次编辑。
- **落位**：`pkg/edit/`（`model.blood`、`hit.blood`、`history.blood`）+ `pinshot/`（`editor.blood`、`editor_view.blood`、`annotation.blood`）。
- **核心能力**：
  - 统一 `MarkKind` / `Mark` 模型（保留稳定 ID、可选 `group_id` 与样式属性）与命令式 `UndoEntry`（`Add`、`Delete`、`Update`、`Batch`）。
  - `Select` 模式：点选已有标注（Z 序最上层优先）、拖动整体移动、拖动手柄改尺寸/端点、选中后改颜色/粗细、`Delete`/`Backspace` 删除、方向键微调（1pt / Shift 10pt）。
  - 绘制图形中按住 `Space` 实时平移当前正在绘制的图形。
- **验收**：现有矩形/箭头/文字零回归；全部新增交互与“预览 == 导出 RGBA8”通过离线单测与 `scripts/verify.sh`。

#### M2（优先批）：高频标注工具集（纯 Blood，零新增 FFI）
- **状态**：已完成
- **目标**：补齐日常截图最高频的脱敏、序号、画笔、荧光笔与基础几何工具，并通过离屏选区合成纹理保证预览与导出完全一致。
- **落位**：`pkg/edit/`（`censor.blood`、`number.blood`、`freeform.blood`、`shapes.blood`）+ `pinshot/` 紧凑工具栏接线。
- **核心能力**：
  - 统一脱敏：`Pixelate`（马赛克块均值 + 最近邻）、`Blur`（纯 Blood 3-pass 可分离 Box Blur 近似高斯）、`Solid`（实心遮挡），均从原始静帧采样，移动/缩放后自动重算。
  - 自增序号圆点：按现有最大序号 + 1，删除/撤销自动回退，按底色亮度自动反色文字。
  - 自由画笔与荧光笔：2 轮 Chaikin 平滑、单点圆点、单笔画局部覆盖图一次性 alpha 混合防自交叠加、Shift 锁定水平/垂直。
  - 椭圆（Shift 正圆）与直线（Shift 45° 吸附）。
  - 统一渲染分层顺序：`脱敏层 → 高亮压暗层（预留） → 其余矢量/文字标注`。
- **验收**：纯 RGBA8 算法均有 1×/2× 与边界裁剪生成图单测；无 CoreImage 依赖；内存峰值可控；通过 `scripts/verify.sh`。

#### M3：智能选区——窗口吸附与像素边缘吸附（纯 Blood + 极薄 ObjC 桥）
- **状态**：已完成
- **目标**：提升框选效率，支持窗口悬停/点击吸附与基于像素梯度的边缘吸附。
- **落位**：
  - `pkg/capture/screen.m`：仅新增 4 个极薄 `CGWindowListCopyWindowInfo` 只读查询函数（排除本进程窗口，保留 Z-order，输出当前屏顶左逻辑坐标窗口列表）并补 `scripts/check-screen.m` 无头检查。
  - `pkg/capture/snap.blood` & `pkg/capture/selection.blood`：纯 Blood 实现窗口悬停命中、点击即选（拖拽阈值 >5pt）、`Tab` 切换吸附开关/重叠候选、按需局部扫描的像素梯度 Boundary Snap（零全屏梯度常驻内存）、`Shift` 锁正方形、`Option` 临时关闭边缘吸附。
- **验收**：模拟窗口列表与生成图离线单测覆盖全部规则，不依赖真实屏幕抓取；通过 `scripts/verify.sh`。

---

### 后续阶段（按需推进；M2 增强批与 M4 核心已提前落地）

#### M2（增强批）：聚光灯高亮、2× 局部放大镜与取色器
- **状态**：已完成
- **落位**：`pkg/edit/highlight.blood`、`pkg/edit/loupe.blood`、`pkg/edit/eyedropper.blood`、`pinshot/editor*.blood`、`pkg/desktop_ui/{desktop_ui.blood,native.m}`。
- **要点**：聚光灯高亮（`H`）采用全高亮并集一次压暗（轻/中/强可调）；放大镜（`G`）支持 2×/3×/4× 局部放大与二次编辑；取色器（`I`）离线直接采样静帧、真机按需仅裁 7×7 局部 patch（无全屏复制），通过 7×7 放大网格 HUD 展示 `#RRGGBB` / `rgb(...)` 并在点击后写入剪贴板并弹出 Toast 提示。

#### M4：多屏捕获与跨屏选区（中度桥接）
- **状态**：已完成
- **落位**：`pkg/capture/screen.m`、`pkg/capture/{multiscreen,screen}.blood`、`pinshot/{multiscreen,editor,editor_view,annotation,main}.blood`。
- **要点**：指针所在屏优先的串行多屏 `SCScreenshotManager` 捕获 + 32×32 网格欠绘制检测与 40ms 重试回退；AppKit 左下与顶左多屏负坐标/混用 1×/2× 缩放换算与 1×/2× 动态标注缩放同步；每屏独立覆盖窗与独立零拷贝外部纹理上传；不规则多屏拼接空洞避让的工具栏/尺寸标签/取色 HUD 定位；结束/取消/失败后经 `pinshot_screens_free` 立即 `munmap` 释放全部整屏缓冲；真机多屏与全屏空间目视验收项已登记于 `docs/native-validation.md`。

#### M5（可选扩展，按需启用）：纯算法长截图拼接 & 薄封装快速 OCR
- **滚动拼接**：`pkg/scroll/` 纯 Blood 实现忽略固定顶栏/底栏/侧栏的位移匹配与增量拼接（上限 30,000px，像素级离线单测），外层仅补极薄截帧驱动。
- **快速 OCR**：`pkg/ocr/` 单次 `VNRecognizeTextRequest` 薄封装（中文 `zh-Hans` 优先于 `en` 防标点误判），针对 macOS 27 进程内 `accurate` 可能卡死风险采用 `.fast` 或子进程超时降级。
