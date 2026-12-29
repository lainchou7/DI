# DI 版权和第三方声明

DI 自有的 Swift 源码和构建脚本按 GNU GPL 第 3 版授权，仅适用该版本（`GPL-3.0-only`）。软件在适用法律允许的范围内不提供担保。源码根目录提供 `LICENSE`。应用中对应的文本位于 `Contents/Resources/Licenses/GPL-3.0.txt`。

## 原生组件

| 组件 | 随源码保留的许可 | 应用内位置（相对 `Contents/Resources/Licenses/`） |
| --- | --- | --- |
| [Sparkle 2.9.2](https://github.com/sparkle-project/Sparkle/tree/2.9.2) | `Vendor/Sparkle-LICENSE.txt`，含附属组件声明 | `Sparkle-LICENSE.txt` |
| [MediaRemoteAdapter](https://github.com/ungive/mediaremote-adapter) | `Vendor/MediaRemoteAdapter/LICENSE`，BSD-3-Clause | `MediaRemoteAdapter-LICENSE.txt` |

`Vendor/` 中的框架是预编译依赖。MediaRemoteAdapter 的框架标注构建号 0.1.0。该标记不能唯一确定上游提交。重分发二进制前，请核实实际依赖对应的源码和构建方式。

## Folia 歌词舞台

快照保留 [Folia 0.8.6](https://github.com/chthollyphile/folia-major/tree/dee99ca420944f16d0f54c6a318ccfe04f7654ce) 的 AGPL-3.0 许可。DI 的宿主页与其一起按 AGPL-3.0 提供。上游归属与说明见 `Folia/LICENSE`、`Folia/VENDORED.md` 和 `Folia/UPSTREAM-NOTICES.md`。上游 README 同时含有非营利用途的说明，分发前请确认这些文字的适用范围。

构建并内嵌舞台时，以下材料位于 `Contents/Resources/FoliaStage/`。请保留原有版权和许可声明。

| 材料 | 位置 |
| --- | --- |
| AGPL-3.0、来源和修改说明 | `LICENSE`、`VENDORED.md`、`UPSTREAM-NOTICES.md` |
| Nebbia 的 raindrop-fx 图片与实现说明，MIT，© 2021 SardineFish | `licenses/nebbiaRaindrop.LICENSE.txt` |
| Living ASCII，MIT，© 2026 Yusen | `licenses/livingAscii.LICENSE.txt` |
| 基于 Fusion Pixel Font 的转换子集及其上游 Ark Pixel、BoutiqueBitmap、Galmuri | `licenses/tune/` 下的说明和四份 OFL 1.1 文本 |
| Cappella 的头像和表情，依上游附带的图片声明 | `licenses/Cappella-avatars.md`、`licenses/Cappella-emoji.md` |
| VisualizerMetaphor 的公开 AGPLv3 选项及原始许可说明 | `licenses/Metaphor.md` |
| 页面、Worker 和 Tailwind CSS 的版本、用途和许可证 | `licenses/npm-index.json`、`licenses/npm-dependencies.md` |

`@pixi/colord` 2.9.6 与 `@react-three/fiber` 9.8.1 的 npm 包仅声明了 MIT 标识。`Folia/di-stage/licenses/` 中的原文分别取自确切版本对应的 [colord 许可](https://github.com/omgovich/colord/blob/5344fbf77b736f81cd33c21050021bc09bc9dd1d/LICENSE.md) 和 [React Three Fiber 许可](https://github.com/pmndrs/react-three-fiber/blob/53ec672ac4a7189711766b87ece18889abbb32d4/LICENSE)。构建时会将其并入清单。Paper Shaders、Dexie 的 NOTICE 及 OpenCC 的第三方许可随各自的许可正文一起收录。

第三方依赖的版本由 `Folia/package-lock.json` 固定。分发者应复核构建工具生成的清单，逐项补齐缺失的许可、来源和版权声明。在线音乐、歌词、封面和远程字体由各自权利人授权，本项目的代码许可不授予其再分发权。

## 再分发

GPLv3 与 AGPLv3 的第 13 条允许将两者覆盖的作品组合和分发，各部分继续受其相应许可约束。对支持远程网络交互的修改版本，还须核对 AGPLv3 第 13 条对该组合的源码提供要求。版权声明、许可文本、修改说明和第三方素材的授权范围均须保留。

分发应用二进制时，请为每个版本提供匹配的完整对应源码，包括 DI 原生宿主、桥接代码、舞台源码、本地改动、锁文件、构建配置和必要的安装信息。采用下载分发时，应在安装包旁清楚标明对应源码的获取方式，且不额外收费。上游 `main` 或通用项目主页无法代替准确的版本对应关系。

有关上游 README 非营利措辞与标准许可的区别，请参阅 `Folia/LICENSE-CONTEXT.md`。
