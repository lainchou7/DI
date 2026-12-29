<!-- di-folia-upstream
repository: https://github.com/chthollyphile/folia-major.git
ref: refs/heads/main
commit: dee99ca420944f16d0f54c6a318ccfe04f7654ce
committed_at: 2026-12-27T13:29:23+08:00
-->

# Folia（vendored 快照）

本目录是 [chthollyphile/folia-major](https://github.com/chthollyphile/folia-major)
的源码快照（上游 `main`，提交 `dee99ca420944f16d0f54c6a318ccfe04f7654ce`，2026-12-27），**许可证 AGPL-3.0**（见 `LICENSE`）。

DI 的全屏歌词舞台（D-086，`Sources/FoliaStage.swift`）把 `di-stage/` 这个
宿主页连同 `src/components/visualizer/` 的原始代码一起构建成静态 bundle，
装进 App 的 `Resources/FoliaStage/`，由 WKWebView 加载渲染。

- 上游 `src/` 作为快照保留。DI 有一个记录在 `VENDORED.manifest.json` 的兼容性 overlay，位于 `src/mods/folium/registries/styles.ts`：真实浏览器支持 CSS layers 时保持原有 cascade layer，测试宿主不支持时使用等价的普通 CSS。DI 自己的其余接入代码在 `di-stage/`。`Folia/.gitignore` 额外忽略 DI 生成的 `dist-di/`，这项仓库元数据不属于上游运行时代码。
- DI 官网下载区提供和安装包对应的舞台源码。源码归档包含 `di-stage/`、
  Folia 上游快照、依赖锁文件和构建脚本，按 AGPL-3.0 分发。
- 重建舞台：安装 Node.js 24 或更新版本，在 `Folia/` 依次运行 `npm ci --ignore-scripts`
  和 `./build-di.sh`。
  `npm test` 运行 DI 舞台的定向测试（`vitest.di.config.ts`）；维护者可用
  `npm run test:upstream` 运行完整上游测试套件。入口页面在生成的 `dist-di/di-stage/index.html`。
- 公开快照不包含自动同步 workflow。更新上游时，先把 `VENDORED.manifest.json` 中的固定提交和 managed paths 与新快照比较，重新应用 `localOverlays`，再运行定向测试、舞台构建和许可证门禁。不要直接覆盖整个目录。
