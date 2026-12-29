# Pinshot · Tinycast 薄适配

`integrations/tinycast/` 把本仓库的 `Pinshot.app` 暴露成两个 Tinycast `no-view` 命令。适配器只负责按固定命令启动应用，不传图像、不持有窗口，也不读取或修改系统剪贴板。

| Tinycast 命令 | 标题 | 实际执行 |
| --- | --- | --- |
| `capture` | 截图 | `/usr/bin/open -g -n <绝对 Pinshot.app 路径> --args --capture` |
| `pin-clipboard` | 剪贴板贴图 | `/usr/bin/open -g -n <绝对 Pinshot.app 路径> --args --clipboard` |

- 路径在打包时解析为绝对路径，写入 `.tcext/Contents/Resources/pinshot-app-path`。
- 不透传 Tinycast 命令参数；固定参数只有 `-g -n <app> --args --capture|--clipboard`。
- `Process` 的 stdin、stdout、stderr 全部指向空设备，与扩展自身的 stdio 协议帧隔离。
- `-g -n` 让 Pinshot 后台新实例启动；成功后直接 `finish` 不带 HUD，减少界面遮挡。失败用 `showFailure` 提示并结束。
- 复用相邻只读仓库 `../tinycast-extensions` 的 Swift Runtime、协议与 manifest 校验，不修改该仓库。

## 构建与打包

```sh
integrations/tinycast/build.sh [path/to/Pinshot.app]
```

默认绑定本仓库的 `build/Pinshot.app`，生成 `build/pinshot.tcext`。也可从任意目录传入自定义 `.app` 绝对或相对路径。产物布局与 `ExtensionPack` 一致，并额外包含绑定的应用路径资源；不安装到 Tinycast，也不创建宿主符号链接。

## 离线验证

```sh
integrations/tinycast/verify.sh
```

检查内容：

1. Swift 单元测试：命令映射、固定启动参数、应用路径资源读取与非法路径拒绝。
2. 打包检查：manifest 校验与 `api: "1.0"` 写入、bundle 布局、可执行权限、PNG 图标、绑定路径资源，并确认拒绝相对路径。
3. 离线协议与命令验证：以伪 `open` 和伪 `Pinshot.app` 路径运行调试版扩展，检查两个命令的帧协议（`finish`、失败 toast）、精确 argv、无额外参数透传、stdin/stdout/stderr 隔离、缺少绑定路径和未知命令的失败路径。

验证不会启动真实 Pinshot、不会触发截图或系统剪贴板，也不会安装扩展或修改 Tinycast 设置。调试构建（`DEBUG`）允许通过环境变量 `PINSHOT_OPEN_EXECUTABLE` 注入伪 `open` 供离线测试；发布构建固定使用 `/usr/bin/open`。
