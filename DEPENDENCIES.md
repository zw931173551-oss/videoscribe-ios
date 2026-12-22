# 模型权重与预编译运行库恢复清单（V1.0.0）

为遵守 GitHub 单文件 **100 MB** 限制并保持源码仓库轻量，模型权重与预编译 XCFramework 不直接提交至 Git 分支，而是统一打包为 Release 附件或在本地按本清单恢复。

## 方式一：一键恢复 GitHub Release 依赖包（推荐）

配套附件：`VideoScribe-V1.0.0-models-and-vendor.tar.gz`  
- 文件大小：`258,785,299` 字节（约 **246.8 MB**）  
- SHA-256：`0b4d0e9e44117b766b14926d08ca5afccc2220b228d6dcb21467eb5fef60d237`

下载后在仓库根目录执行：

```bash
# 从本地已下载压缩包恢复（默认自动校验上方 SHA-256）
./scripts/fetch_assets.sh --archive /path/to/VideoScribe-V1.0.0-models-and-vendor.tar.gz

# 或直接提供 GitHub Release 下载 URL 自动拉取、校验并解压
./scripts/fetch_assets.sh --release-url https://github.com/zw931173551-oss/videoscribe-ios/releases/download/v1.0.0/VideoScribe-V1.0.0-models-and-vendor.tar.gz
```

## 方式二：文件明细与实测校验值（手动恢复对照）

解压或手动放置后，各路径字节数与 `shasum -a 256` 实测值如下：

| 相对路径 | 字节数 | SHA-256 | 上游来源与协议 |
| --- | ---: | --- | --- |
| `ios-native/Transcription/Models/model.int8.onnx` | `239,233,841` | `c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51` | [SenseVoice Small int8](https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/tree/2365baeacb507f821a0c8120fcee3d484dba7a07) · FunASR 1.1 |
| `ios-native/Transcription/Models/tokens.txt` | `315,894` | `f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc` | 同上 · FunASR 1.1 |
| `ios-native/Transcription/Models/migan_v2_512.mlmodelc/weights/weight.bin` | `13,953,600` | `1830496ee70c9ffd615d781f42298be92972530acf7433faaff9ca92744acc8c` | [MI-GAN v2](https://github.com/Picsart-AI-Research/MI-GAN)（已编译 CoreML MLProgram，约 14 MB）· MIT |
| `ios-native/Transcription/Models/sherpa-onnx-spleeter-2stems-fp16/accompaniment.fp16.onnx` | `19,681,024` | `d14cea55793cc531a5875f5f4da08207d1c5ab9292e8e0099a104eecb014fcc0` | `sherpa-onnx-spleeter-2stems-fp16` · MIT |
| `ios-native/Transcription/Models/sherpa-onnx-spleeter-2stems-fp16/vocals.fp16.onnx` | `19,681,017` | `24cef84aedcd1fe87c0b743ef3370ad34dc1fabf6c9014d6128a75a538c7b668` | `sherpa-onnx-spleeter-2stems-fp16` · MIT |
| `ios-native/Transcription/Vendor/onnxruntime.xcframework` | 约 `133 MB` | — | [onnxruntime-libs](https://github.com/csukuangfj/onnxruntime-libs)（1.28.2，含 `ios-arm64` 与模拟器切片）· MIT |
| `ios-native/Transcription/Vendor/sherpa-onnx.xcframework` | 约 `59 MB` | — | [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)（v2.0.1，含 `ios-arm64` 与模拟器切片）· Apache-2.0 |

> **上游版本差异提示**：`csukuangfj/onnxruntime-libs` 的 `v1.28.2` 标签下 `Package.swift` 曾指向不同归档；若手动下载，请核对包内实际版本、许可声明与校验值后再使用。恢复后的所有文件均已被 `.gitignore` 忽略，不会被误提交至 Git。
