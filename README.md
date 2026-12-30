# 自媒体助手（VideoScribe）V1.0.1

面向短视频口播创作者的 **iOS 18.1+ 原生离线工具箱**（纯 Swift / SwiftUI）。核心音视频转写、音轨分离、去字幕、语音跟读全屏提词与图片擦除抠图均在 iPhone 本机执行，无需自建服务器，也不上传你的原素材或文稿。

> **开源版本说明**：本仓库当前为 **V1.0.1（Build 42）** 干净源码发布版（无任何个人签名资产或硬编码密钥）。你可以直接从 [Releases](https://github.com/zw931173551-oss/videoscribe-ios/releases) 下载**成品无签名 `.ipa`** 自签安装，也可以按下方教程自行编译。模型权重与预编译 XCFramework 单独通过 Release 依赖包分发，见 [DEPENDENCIES.md](DEPENDENCIES.md)。

[直接安装 IPA](#方式一直接下载成品-ipa-自签安装推荐) · [界面预览](#界面预览) · [核心功能](#核心功能) · [从零构建教程](#从零构建教程) · [第三方许可](THIRD_PARTY_NOTICES.md) · [免责声明](#使用边界与免责声明)

---

## 方式一：直接下载成品 IPA 自签安装（推荐）

前往 [GitHub Releases](https://github.com/zw931173551-oss/videoscribe-ios/releases) 下载最新 **`VideoScribe-V1.0.1-unsigned.ipa`**（已内置全部离线模型）：

- **Mac 用户（最稳，推荐）**：使用你自己的免费 Apple ID 在 Xcode 登录一次后，运行本仓库内置的 [scripts/mac_auto_resign.sh](scripts/mac_auto_resign.sh) 即可免密签名并安装到你的 iPhone（无需 SideStore / LocalDevVPN，支持 USB 或同 Wi-Fi 无线续签，原地覆盖 100% 保留原有数据；注：免费个人账号默认剥离系统分享扩展 `ShareExtension` 以避免超出 3 应用槽位上限）：
  ```bash
  # 先插线运行 xcrun devicectl list devices 查看你的 iPhone UDID
  IPA_PATH=./VideoScribe-V1.0.1-unsigned.ipa DEVICE_UDID=你的UDID TEAM_ID=你的TeamID ./scripts/mac_auto_resign.sh
  ```
- **Windows 用户**：可使用 **AltStore Classic**（电脑运行 AltServer 同 Wi-Fi 自动刷新）或 **Sideloadly**，用自己的 Apple ID 自签安装；若后续 SideStore 修复 Apple 登录校验（`-20970`），也可继续使用 SideStore。
- **免费签名说明**：使用免费个人 Apple ID 签名时，苹果限制每 7 天过期一次；重新覆盖安装不会丢失 App 内已保存的文稿与视频。

---

## 界面预览

以下截图均来自 V1.0.0（Build 41）在 iOS 模拟器的实际运行画面（无隐私数据）：

<table>
  <tr>
    <td align="center"><img src="docs/images/01_home.jpg" width="180" alt="首页" /><br /><sub>首页工作台</sub></td>
    <td align="center"><img src="docs/images/02_create_rewrite.jpg" width="180" alt="AI 改写" /><br /><sub>创作 · AI 改写</sub></td>
    <td align="center"><img src="docs/images/03_create_teleprompter.jpg" width="180" alt="提词器设置" /><br /><sub>创作 · 提词器设置</sub></td>
    <td align="center"><img src="docs/images/04_create_photo.jpg" width="180" alt="图片工作室" /><br /><sub>创作 · 图片工作室</sub></td>
    <td align="center"><img src="docs/images/05_teleprompter_fullscreen.jpg" width="180" alt="全屏提词" /><br /><sub>全屏提词（柔光聚焦带）</sub></td>
  </tr>
</table>

---

## 核心功能

底部采用简洁 4 Tab 结构（`首页` / `创作` / `记录` / `设置`）：

1. **首页工作台**：
   - **离线口播转写**：内置 `sherpa-onnx` + `SenseVoice Small int8`，断网即可将本地视频、音频或现场录音转为带时间轴的分段文稿，支持逐段校对、定位播放及导出 TXT / SRT。
   - **视频去字幕（均衡 / 无痕两档）**：基于本地视觉识别与 `MI-GAN v2` CoreML 修复模型，去除画面固定/常见字幕并保留原声与画幅。
   - **音轨分离与提取**：基于 `Spleeter 2 stems FP16` 在本机一键分离独立人声与背景音乐，支持试听、保存和导出。
   - **系统分享导入 & 公开链接读取**：附带 iOS `ShareExtension`，可从系统分享表直接导入视频/图片/文字；支持粘贴抖音、小红书、快手公开分享链接尝试读取（**见下方免责声明**）。
2. **创作中心**：
   - **AI 文案改写**：提供口播去重、爆款开头钩子、标题与话题、合规去敏改写与自定义指令；支持本机 **Apple Intelligence**（在支持的机型与地区可用）免费打底，或填写用户自带的 **BYOK** 接口（DeepSeek、OpenAI 兼容接口等，密钥仅存本机 Keychain/设置）。
   - **AI 语音跟读全屏提词器**：默认支持本机离线语音跟读（读完当前行自动平滑跳至下一行，不读不滚，支持中文同音容错与 60 秒长播自动续接），同时保留匀速滚动一键切换；底层柔光羽化聚焦带 + 左右外缘指针（不压字）、上下渐隐遮罩、镜像翻转，并支持「前置镜头取景 + 边看边录（不抢麦、录完自动存相册）」。
   - **图片工作室**：本地 `MI-GAN v2` 涂抹擦除水印/路人，以及基于 Apple `Vision` 的离线一键抠图与描边贴纸导出。
3. **记录管理**：统一管理转写文稿、校对草稿、音视频与图片产物，支持搜索过滤、单条/批量删除（删除持久化可断点续作）与关联原素材引用保护。
4. **设置与备份**：内置 6 款主题背景（海岸公路、街头拍摄、创作桌面、纸纹、丝绸、亚麻）+ 自定义相册背景与淡化度调节；支持整套本机 ZIP 备份与冲突保护恢复；底部极简展示当前签名到期时间与可选提醒。

---

## 环境要求

- **macOS**（Apple Silicon 或 Intel）与 **Xcode 16+**（iOS 18.1+ SDK；本项目在 Xcode 27.2 / iOS 27.2 环境下完成构建与模拟器测试）
- **iOS 18.1+** 真机或模拟器
- 自己的 Apple ID（免费个人账号即可在真机调试或通过 SideStore 签名安装，但需注意免费签名通常每 7 天过期一次）

---

## 从零构建教程

### 第 1 步：克隆源码

```bash
git clone https://github.com/zw931173551-oss/videoscribe-ios.git
cd videoscribe-ios
```

### 第 2 步：恢复模型权重与预编译运行库（约 472 MB 未压缩）

由于 GitHub 单文件上传限制为 100 MB，`model.int8.onnx`（约 228 MiB）等大文件存放在 Release 附件中。下载 Release 压缩包 `VideoScribe-V1.0.0-models-and-vendor.tar.gz` 后，执行一键恢复脚本（自动校验 SHA-256 并检查关键文件完整性）：

```bash
# 方式 A：使用本地已下载的 Release 压缩包
./scripts/fetch_assets.sh --archive /path/to/VideoScribe-V1.0.0-models-and-vendor.tar.gz

# 方式 B：直接通过 GitHub Release 下载链接拉取并恢复
./scripts/fetch_assets.sh --release-url https://github.com/zw931173551-oss/videoscribe-ios/releases/download/v1.0.0/VideoScribe-V1.0.0-models-and-vendor.tar.gz
```

也可以参考 [DEPENDENCIES.md](DEPENDENCIES.md) 逐项从上游官方地址手动下载并核对哈希。

### 第 3 步：打开 Xcode 并配置你自己的签名

```bash
open ios-native/VideoScribe.xcodeproj
```

1. 选中工程根目录 → 分别点开 `VideoScribe` 和 `VideoScribeShare` 两个 Target 的 **Signing & Capabilities**。
2. 在 **Team** 下拉菜单选择你自己的 Apple 开发团队（本开源包已清空作者原 Team ID）。
3. 按需修改 **Bundle Identifier**（主应用如 `com.yourname.videoscribe`，分享扩展必须保持为其子前缀 `com.yourname.videoscribe.share`），并确保两个 Target 的 **App Group**（`ios-native/Shared.entitlements` 与 `ios-native/UI/GroupContainer.swift` 中的默认值）保持一致。

### 第 4 步：运行或打包无签名 IPA

- **直接真机 / 模拟器运行**：在 Xcode 选择 `VideoScribe` scheme 与目标设备，按 `⌘R` 编译运行。
- **打包无签名 Release IPA（供 SideStore 等工具自签）**：

```bash
xcodebuild -project ios-native/VideoScribe.xcodeproj \
  -scheme VideoScribe \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath /tmp/vs_build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

python3 scripts/package_ipa.py \
  /tmp/vs_build/Build/Products/Release-iphoneos/VideoScribe.app \
  ./VideoScribe-V1.0.1-unsigned.ipa
```

---

## 目录结构

```text
.
├── LICENSE                        # MIT 开源许可
├── README.md                      # 项目说明（本文件）
├── DEPENDENCIES.md                # 模型与运行库校验清单及恢复说明
├── THIRD_PARTY_NOTICES.md         # 第三方代码、模型与词库独立许可声明
├── docs/images/                   # 界面预览图（已压缩）
├── scripts/
│   ├── fetch_assets.sh            # 一键恢复 Release 模型与 XCFramework
│   ├── mac_auto_resign.sh         # Mac 官方 Xcode 通道免密续签模板脚本
│   └── package_ipa.py             # 无 AppleDouble 元数据的 IPA 打包脚本
└── ios-native/
    ├── VideoScribe.xcodeproj/     # Xcode 工程（iOS 18.1+，V1.0.1 Build 42）
    ├── VideoScribeApp.swift       # 应用入口
    ├── ShareExtension/            # 系统分享扩展
    ├── Downloader/                # 公开链接实验性解析模块
    ├── Transcription/             # sherpa-onnx / SenseVoice 封装、词库及模型占位目录
    ├── UI/                        # 全套 SwiftUI 页面、提词器、图片工作室、去字幕与备份逻辑
    └── UITests/                   # XCUITest 自动化回归用例
```

---

## 使用边界与免责声明

1. **公开视频链接解析合规提示**：`ios-native/Downloader/NativePlatformDownloader.swift` 包含针对抖音、小红书、快手公开分享页面的实验性解析逻辑。**该功能仅供个人学习交流以及处理你本人拥有合法版权的公开素材使用**，严禁用于侵权搬运、绕过平台付费/登录限制或大规模商业抓取。受各平台权限、反爬验证及页面改版影响，不保证所有链接长期可用。
2. **第三方大模型与 BYOK 费用**：App 本身不包含任何云端后端或内置付费 API Key；如启用 DeepSeek 或其他 OpenAI 兼容接口进行 AI 改写，密钥仅保存在你的本机设备中，产生的一切调用费用均由你本人直接向对应服务商承担。
3. **本机能力限制**：Apple Intelligence 改写能力依赖支持该功能的 iPhone 机型、系统版本及地区策略；离线语音转写准确率受环境噪声、方言、语速影响，重要人名、品牌与数字请结合原视频人工校对（可配合内置离线品牌词库辅助检索）。
4. **隐私与数据安全**：文稿、录音、图片及备份均保存在你的设备本地，不会回传到作者服务器。开源版本仅保留功能源码，不包含任何作者私有交接记录、签名文件或真实用户数据。

---

## 开源协议

- 原创源码采用 [MIT License](LICENSE)。
- **SenseVoice Small int8** 模型权重适用独立的 **FunASR Model Open Source License Agreement 1.1**；其余第三方运行库与词库分别适用 Apache-2.0 / MIT / BSD-3-Clause / CC0 / Unicode License V3。详情请务必阅读 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
