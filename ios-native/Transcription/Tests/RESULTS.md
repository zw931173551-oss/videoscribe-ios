# 最近一次本机回归结果

- 执行时间：2026-10-31 17:35，Mac，本机离线框架缓存。
- 工具：Xcode 27.2（27B52）、Apple Swift 6.4.2，`arm64-apple-macosx27.0.0`。
- 命令：`VIDEO_SCRIBE_TEST_OFFLINE=1 ./ios-native/Transcription/Tests/run.sh`
- 退出码：0。

实际程序输出：

```text
PASS: configuration pointer lifetime, nil handles/results and cleanup
PASS: quiet nonzero audio and overlapping boundary sample coverage
PASS: short public Chinese fixture matched expected terms
PASS: six-repeat fixture contained expected keyword 6 times; overlap warning present
NOTE: this is a Mac test, not iPhone hardware or full accuracy validation
PASS: extractive selection keeps source text and order; deduplicates conservatively; preserves changed numbers and negations
```

本次没有使用用户视频或文稿。结果只证明上述 Mac 测试覆盖的行为；不代表 iPhone 真机测试，也不证明所有口播均无漏字或重复。

另以空缓存目录运行离线模式，程序返回非零状态并明确报告缺少依赖；未将缺少框架当作测试通过。
