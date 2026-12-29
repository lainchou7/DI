# 关于 Folia 0.8.6 的许可说明

本文由 DI 在 2026-12-28 整理，仅记录候选快照的依据和待确认事项。上游许可和版权声明保留原文。本说明不增加许可条件，也不代表上游意见。

## 快照使用的材料

采用 [上游固定提交](https://github.com/chthollyphile/folia-major/tree/dee99ca420944f16d0f54c6a318ccfe04f7654ce)，包版本为 0.8.6。[许可证全文](LICENSE) 与上游相同。[上游包清单](https://github.com/chthollyphile/folia-major/blob/dee99ca420944f16d0f54c6a318ccfe04f7654ce/package.json) 的许可字段为 `AGPL-3.0`。本地构建调整见 [VENDORED.md](VENDORED.md)。

[中文 README](https://github.com/chthollyphile/folia-major/blob/dee99ca420944f16d0f54c6a318ccfe04f7654ce/README.md#L241-L267) 和 [英文 README](https://github.com/chthollyphile/folia-major/blob/dee99ca420944f16d0f54c6a318ccfe04f7654ce/README.en.md#L241-L266) 同时提到仓库和源码仅供学习、交流和非营利测试，并声明使用 AGPL-3.0。中文原文节选见 [UPSTREAM-NOTICES.md](UPSTREAM-NOTICES.md)。措辞明确提到源码，不能直接推定只涉及流媒体内容。

## 标准许可的相关条款

- [AGPLv3 第 4 条](https://www.gnu.org/licenses/agpl-3.0.html#section4)允许收费或免费提供副本。非营利用途限制与标准许可授予的自由存在冲突。
- [第 7 条](https://www.gnu.org/licenses/agpl-3.0.html#section7)规定对同时标有该许可证和进一步限制的作品可如何处理附加条款。[第 10 条](https://www.gnu.org/licenses/agpl-3.0.html#section10)禁止向下游增加进一步限制。DI 没有把上述 README 措辞作为新的下游许可条件。若另有无法同时履行的独立义务，应按[第 12 条](https://www.gnu.org/licenses/agpl-3.0.html#section12)处理。
- [GPLv3 第 13 条](https://www.gnu.org/licenses/gpl-3.0.html#section13)和 [AGPLv3 第 13 条](https://www.gnu.org/licenses/agpl-3.0.html#section13)允许两种许可覆盖的作品组合，各部分适用相应许可。若修改版支持远程用户经网络交互，应按该条规定提供包含相关 GPLv3 部分的对应源码。普通二进制分发还适用[第 6 条](https://www.gnu.org/licenses/agpl-3.0.html#section6)。

## 当前 DI 发布范围

DI 当前按非商业开源范围发布，保留上游 README 中关于个人学习、技术交流和非营利测试的原文。这个发布范围不主张商业使用权限，也不把 DI 的 GPLv3 原生宿主与 AGPLv3 舞台组合解释为获得了上游专属例外。

## 仍需确认

维护者曾就 [BiliPlayer 的集成](https://github.com/chthollyphile/folia-major/issues/1344#issuecomment-7156600647) 要求整个集成项目按 AGPL 开源并提供完整对应源码。另一次针对 [VRChat 的讨论](https://github.com/chthollyphile/folia-major/issues/1570#issuecomment-8125819910) 只为指定项目和部分代码讨论了额外例外。这两次答复都没有直接确认 DI 的 GPLv3 原生宿主与 AGPLv3 本地 WKWebView 舞台组合，也没有澄清非营利措辞。

再分发前请核对上游对非营利措辞的解释，以及具体文件、素材和外部贡献是否另有条件。此快照不包含其他项目获授的专属例外，也未对 DI 作出商业使用已获确认的声明。
