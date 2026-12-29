# Pinshot

- 产品边界与验收场景见 docs/PRD.md。当前阶段和已验证范围见 docs/roadmap.md。
- 在仓库根运行 scripts/bootstrap.sh 获取锁定版本的 Blood。使用项目内 .local-tools/blood，语言和工具说明见 .local-tools/share/skill/SKILL.md。
- 修改 Blood 后跑相关测试，整合后运行 `scripts/verify.sh`（check、lint、test、原生构建）。`scripts/build.sh [app|focus]` 只做打包构建，默认 app 生成 build/Pinshot.app。原生窗口行为单独验证，记录启动方式和未覆盖场景。
- 测试默认使用生成图片和 ui.desktop.Host.Memory。不要在自动测试中读写用户的通用剪贴板、抓取屏幕或触发隐私授权。
- 共享入口、依赖锁、工作区配置和最终提交由主控负责。保留原始参考文件，避免暂存本地工具链和构建产物。
