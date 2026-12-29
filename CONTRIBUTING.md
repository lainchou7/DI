# 参与 DI 开发

## 开发环境

使用 macOS 15 或更新版本，安装带 macOS 26 或更新 SDK 的 Swift 工具链。原生部分按 Swift 5 语言模式编译。图标成品已包含在目录中。只有重新生成图标时才需要完整 Xcode 中的 `actool`。

日常开发先按 [README](README.md) 构建并检查开发包。普通模式与开发模式共用应用标识。请勿将本地构建拷贝到已安装应用的路径。签名变化后，系统权限可能需要重新授权。

## 验证改动

- 原生改动请执行 `./build-dev.sh` 和 `./scripts/check-development.sh`。窗口和手势请同时验证真实屏幕上的操作，说明 macOS 版本及屏幕类型。
- 需要检查全屏歌词转场的几何和首帧时，可从项目根目录构建并运行独立检查程序。

```bash
swiftc -swift-version 5 -parse-as-library Sources/LyricStageTransition.swift scripts/check-lyric-stage-transition.swift -o Build/Dev/check-lyric-stage-transition
```

```bash
Build/Dev/check-lyric-stage-transition
```

- 修改 Folia 集成时，请按 [Folia 构建说明](Folia/VENDORED.md) 运行定向测试，重建舞台并确认打包资源。请把接入代码保留在 `Folia/di-stage/`，记录上游版本和本地差异。生成 Folia 源码归档后，运行 `node scripts/check-folia-source-archive.mjs ARCHIVE.tar.gz`，确保没有备份、生成物、依赖目录或本机协作文件。
- 音量和亮度测试请使用可控的测试应用和设备。避免影响其他应用正在播放的内容。

## 提交前

说明改动目的、验证方法和仍未覆盖的情况。保持单次改动聚焦。加入外部源码、图片、字体或二进制组件时，请记录来源、版本、授权范围和必须保留的许可原文。

不要提交凭据、真实用户数据、构建产物、依赖安装目录、诊断日志或包含私人内容的截图。提交安全问题前请先阅读 [SECURITY.md](SECURITY.md)。
