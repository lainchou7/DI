# DI

DI 是常驻菜单栏的 macOS 工具。在带刘海的屏幕上，音乐封面和实时波形分列刘海两侧。在外接屏和普通无刘海内建屏上，它们显示在顶部的悬浮胶囊里。

点击岛可以展开播放器。把文件拖上去可以暂存文件位置。控制页可以分别调节各应用的音量、输出设备和各屏亮度。点击播放器右上角的波形可以打开全屏歌词。

适用于 macOS 15 及以上版本。配备原生灵动岛的内建屏暂未适配，同机外接屏仍在支持范围内。

## 从源码开始

在 Mac 上准备包含 Swift 编译器和 macOS 26 或更新 SDK 的 Xcode 或命令行工具。部署目标是 macOS 15。项目直接调用 `swiftc`，无需创建 Xcode 工程。请从解压后的 DI 根目录执行命令。

### 构建开发模式

```bash
./build-dev.sh
```

开发包位于 `Build/Dev/DI.app`。只构建原生部分即可使用 SwiftUI 歌词舞台。此步骤不需要 Node.js、Git 仓库、网站或发布密钥。

```bash
./scripts/check-development.sh
```

### 选装 Folia 全屏歌词舞台

使用 Node.js 24 和 npm。首次安装需要访问锁文件列出的依赖源。构建结束后重新打包原生应用。

```bash
npm ci --prefix Folia --ignore-scripts --no-audit --no-fund
```

```bash
npm run typecheck --prefix Folia
```

```bash
npm test --prefix Folia
```

```bash
./Folia/build-di.sh
```

```bash
./build-dev.sh
```

```bash
./scripts/check-development.sh --with-folia
```

[舞台说明](Folia/VENDORED.md) 记录了上游版本、快照范围、重建方法和许可文件位置。

### 运行前须知

普通模式和开发模式都使用 `com.lainchou.di`。本地构建默认临时签名，macOS 可能要求重新授权。开发模式使用独立的偏好域 `com.lainchou.di.development`，禁用更新、匿名统计和开机自启。它会尝试让正在运行的 DI 退出，并在正常退出后尝试恢复原来的普通模式应用。开始前请保存工作并退出其他 DI 实例。

```bash
./run-dev.sh
```

`run-dev.sh` 会先重建，再以 `--dev` 启动开发模式。如果只想构建普通模式，执行 `DI_BUILD_FLAVOR=user ./build.sh`，产物位于根目录 `DI.app`。脚本不会安装到 `/Applications`。普通源码构建默认使用 development flavor，不启用维护者更新、匿名统计或开机自启；user flavor 需要固定的 `Lain Chou Local Codesign` 身份。

## 数据和权限

- 系统音频权限用于当前音乐进程的波形及按应用调音。DI 不采集屏幕画面或麦克风输入。
- 辅助功能权限用于网易云音乐喜欢状态、可选亮度键和支持系统上的菜单栏布局检测。文件托盘保存文件书签和路径，可能缓存缩略图。
- 全屏歌词会用歌名和歌手搜索网易云音乐与 LRCLIB，匹配后可能把网易云歌曲 ID 发给 AMLL 获取 TTML。第三方服务有各自的使用条件。
- 普通模式的匿名统计可在设置中关闭。上报内容包含随机安装标识、应用版本及构建号、macOS 主版本和处理器架构。分享开发日志前请检查曲目信息与本机路径。

## 阅读源码

| 目录 | 入口 |
| --- | --- |
| [Sources](Sources/) | `App.swift` 管理应用生命周期，`NotchUI.swift` 管理岛与交互，`AppEnvironment.swift` 区分运行模式 |
| [Folia](Folia/) | 全屏歌词使用的渲染源码、宿主页和锁定依赖清单 |
| [Vendor](Vendor/) | 所需的预编译框架、媒体桥接脚本及原许可 |
| [icon](icon/) | 图标生成代码、设计文件和编译后的资源 |

## 许可证与参与

DI 自有的原生应用源码和根目录构建脚本采用 [GNU GPL 第 3 版](LICENSE)（`GPL-3.0-only`）。Folia 舞台和宿主页按 [GNU AGPL 第 3 版](Folia/LICENSE) 提供。本仓库和当前 DI 发布范围定位为非商业开源项目，按上游 README 保留的非营利用途说明发布，不主张商业使用权限，也不宣称获得上游针对 DI 组合的特别例外。再分发前请查看 [上游原文](Folia/UPSTREAM-NOTICES.md) 与 [第三方声明](NOTICE.md)。

这是 DI 的公开源码快照，不包含 Git 历史、构建输出、依赖安装目录或发布凭据。它面向社区重建和贡献，正式安装包与对应源码归档应由发布记录绑定。贡献前请阅读 [贡献指南](CONTRIBUTING.md) 和 [安全问题报告](SECURITY.md)。


## 仓库边界

`Website/` 是 DI 的独立网站仓库，不包含在本仓库中；它有自己的许可证、构建、测试和 Cloudflare Pages 发布边界。DI App 的公开安装包、更新清单和 Folia 对应源码归档以官网发布记录为准。
