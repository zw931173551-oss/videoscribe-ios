# 第三方组件与模型许可声明（V1.0.0）

本项目（自媒体助手 / VideoScribe）原创 Swift / SwiftUI 源码采用根目录 [MIT License](LICENSE)。以下第三方运行库、预训练模型及公开词库各自适用其独立许可证，使用、修改或再分发时必须保留对应版权声明与出处说明。

本仓库源码树**不包含**大型模型权重与预编译 XCFramework 二进制；它们通过配套 GitHub Release 附件或各上游官方源单独获取（详见 [DEPENDENCIES.md](DEPENDENCIES.md)）。

## 1. 语音识别与推理引擎

| 组件 | 版本 | 上游来源 | 许可证 | 关键义务 / 说明 |
| --- | --- | --- | --- | --- |
| **sherpa-onnx** | 2.0.1 | https://github.com/k2-fsa/sherpa-onnx（commit `935e5ded3d949a8b557ac44ef4dad03a7d2038e7`） | Apache-2.0 | 见 `ios-native/Transcription/Models/SHERPA_LICENSE`；Swift 封装有一处本地适配（`import SherpaOnnxC`） |
| **ONNX Runtime** | 1.28.2 | https://github.com/microsoft/onnxruntime（iOS 分发包来自 `csukuangfj/onnxruntime-libs`） | MIT | 见 `ios-native/Transcription/Models/ONNXRUNTIME_LICENSE` |
| **SenseVoice Small int8** | `2024-07-17` | https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17（revision `2365baeacb507f821a0c8120fcee3d484dba7a07`） | **FunASR Model Open Source License Agreement 1.1** | 模型权重适用独立协议，**不可用 Apache/MIT 替代**；完整条款见 `ios-native/Transcription/Models/MODEL_LICENSE`，须保留出处、作者（Alibaba Group / FunAudioLLM）与模型名称 |

## 2. 音轨分离与本地图像修复模型

| 组件 | 上游来源 | 许可证 | 说明 |
| --- | --- | --- | --- |
| **Spleeter 2 stems FP16** | `sherpa-onnx-spleeter-2stems-fp16`（源自 Deezer Spleeter 开源双轨分离模型转换） | MIT | 随模型保留 `LICENSE.txt` 与 `NOTICE.txt`（位于 `ios-native/Transcription/Models/sherpa-onnx-spleeter-2stems-fp16/`） |
| **MI-GAN v2**（512×512） | https://github.com/Picsart-AI-Research/MI-GAN | MIT | 本地 CoreML 编译包 `migan_v2_512.mlmodelc`，用于图片局部擦除与去字幕修复（Picsart AI Research） |

## 3. 离线品牌词库与字音数据

| 数据源 | 许可证 | 说明 |
| --- | --- | --- |
| [Name Suggestion Index 8.0.20261101](https://github.com/osmlab/name-suggestion-index) | BSD-3-Clause | 仅提取中文商业品牌名称与英文别名；随附 `NameSuggestionIndex-LICENSE.txt` |
| [Wikidata 品牌标签](https://www.wikidata.org/wiki/Wikidata:Data_access) | CC0 | 仅保留名称，不含商标图像、营销文案或价格 |
| [Unicode Unihan 17.0.0](https://www.unicode.org/Public/17.0.0/ucd/Unihan.zip) | Unicode License V3 | 仅提取 `kTGHZ2013` 多音字读法用于人工核对候选 |

详见 `ios-native/Transcription/BrandData/SOURCES.txt` 与 `ios-native/Transcription/Models/THIRD_PARTY_NOTICES.txt`。

## 4. Apple 系统框架

应用调用 `SwiftUI`、`AVFoundation`、`Photos` / `PhotosUI`、`Vision`、`CoreML`、`Speech`、`FoundationModels`（在支持的机型与系统上可选）及 `Security` / `WebKit` 等 iOS 系统框架，均随 Xcode / iOS SDK 提供并受 Apple 开发者协议约束，本仓库不重新分发任何 Apple SDK 组件。
