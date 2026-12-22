# 本机转写回归测试

这个目录保留开发者可重复执行的测试，不要求用户操作手机。测试不读取用户视频、文稿、分享链接、账号或其他私人任务。

## 运行

在安装了 Xcode 命令行工具的 Mac 上，执行：

```sh
./ios-native/Transcription/Tests/run.sh
```

脚本需要工程内已校验的 `Transcription/Models/model.int8.onnx`、`tokens.txt` 和 `MODEL_LICENSE`。若没有本地缓存，首次运行会从上游 GitHub 下载固定版本的 **macOS 测试用** sherpa-onnx 和 ONNX Runtime 静态框架，校验压缩包 SHA-256，然后缓存到 `Tests/.cache/`。这些文件不属于 iPhone App，也不从手机上传音频。当前工作区已准备好本机框架缓存，可以离线运行。

如果已经准备好两个相同版本、相同校验值的框架压缩包，可使用其他缓存目录，并禁止联网下载；也可以将两个已解压的 `sherpa-onnx.xcframework` 与 `onnxruntime.xcframework` 放在缓存目录下的 `frameworks/` 文件夹中，脚本会校验框架二进制和使用的 sherpa 头文件、模块映射：

```sh
VIDEO_SCRIBE_TEST_CACHE=/绝对路径/缓存目录 VIDEO_SCRIBE_TEST_OFFLINE=1 ./ios-native/Transcription/Tests/run.sh
```

缓存缺失、下载失败或校验不符会直接报错，不会模拟通过。依赖版本与上游源：

- sherpa-onnx 2.0.1，源代码固定修订 `935e5ded3d949a8b557ac44ef4dad03a7d2038e7`，Apache-2.0；Mac 测试框架压缩包 SHA-256 `3c378789ebcbf3b1fb2e7cf0c58dae8e5629001598148aee2edd4494dc939a27`。
- ONNX Runtime 1.28.2，MIT；Mac 测试框架压缩包 SHA-256 `cb0b0bec912c77229517c463e28a3fac9674c521f9599919efff1ef2b42f3da0`。
- SenseVoice int8 权重适用单独的 FunASR Model Open Source License Agreement 1.1，详见工程 `Transcription/Models/MODEL_LICENSE` 和 `THIRD_PARTY_NOTICES.txt`。

脚本运行时会新建私有临时目录，组装测试源、解压已校验框架并生成重复样本；结束后只清理本次新建的临时目录，不删除输入样本、模型或用户资料。

## 测试范围

1. `SafetyChecks.swift` 用假的 C API 返回值测试配置字符串生命周期；模拟 recognizer、stream、result 返回空指针，检查程序返回错误和释放对象；检查极低但非零音量不被当作全零、重叠切分不会留下样本空洞。
2. `FixtureTranscriptionChecks.swift` 实际调用本机 sherpa-onnx + SenseVoice，识别一个公开中文短语音；随后由同一段语音拼成 6 次重复、约 62 秒的样本，检查关键词至少出现 6 次且程序提示交界处可能重复。
3. `SummaryChecks.swift` 使用合成的短文检查摘句保留原文和顺序、去除重复、保留数字和否定条件差异。重点由词频和规则评分产生，不是 AI 语义理解。

**这不是 iPhone 真机测试，也不能证明所有视频或每一个字都完整。** 测试用的回调失败路径为模拟；原生 C/C++ 内部问题、不同音质与背景音乐、速度、手机内存和耗电仍需实际验证。重复样本检查只覆盖特定关键词，不证明无漏句或无重复。

## 样本来源

`Fixtures/fleurs-zh.wav` 是 Google FLEURS 普通话测试集的一条真实录音，直接复制公开归档成员，没有读取或使用用户内容。

- 数据集及作者：Google FLEURS contributors，https://huggingface.co/datasets/google/fleurs
- 数据版本：`70bb2e84b976b7e960aa89f1c648e09c59f894dd`
- 原归档成员：`test/10026684690566417990.wav`；本地文件只改名为 `fleurs-zh.wav`。
- 许可：CC BY 4.0，https://creativecommons.org/licenses/by/4.0/
- 样本 SHA-256：`a72c0b59fdba80850552af7991de07f9f4940846d2d70f0890eeb153c40f164b`
- 原始参考文本及归档来源也记录在工程根目录 `tests/fixtures/fleurs-zh.source.json`。测试代码仅检查关键词，不输出完整文字。
