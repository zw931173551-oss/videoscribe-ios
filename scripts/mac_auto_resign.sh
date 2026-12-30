#!/bin/bash
set -euo pipefail

# ==============================================================================
# VideoScribe（自媒体助手）Mac 官方 Xcode 通道一键免密续签模板脚本
# 适用场景：免费个人 Apple ID（7 天签名），无需 SideStore / LocalDevVPN
# 使用前请先填写下方 3 个参数，并确保已在 Xcode → Settings → Accounts 登录你的 Apple ID
# ==============================================================================

# 1) 你的无签名 IPA 路径（从 GitHub Release 下载或本地编译）
IPA_PATH="${IPA_PATH:-./VideoScribe-V1.0.1-unsigned.ipa}"

# 2) 你的 iPhone UDID（插线运行 `xcrun devicectl list devices` 查看）
DEVICE_UDID="${DEVICE_UDID:-YOUR_IPHONE_UDID}"

# 3) 你的个人免费 Team ID（在 Xcode Signing & Capabilities 或钥匙串证书 OU= 后查看）
TEAM_ID="${TEAM_ID:-YOUR_TEAM_ID}"

# 4) 你的专属 Bundle ID（保持与首次安装一致即可原地覆盖保留数据）
BUNDLE_ID="${BUNDLE_ID:-com.videoscribe.local.${TEAM_ID}}"

if [[ "$DEVICE_UDID" == "YOUR_IPHONE_UDID" || "$TEAM_ID" == "YOUR_TEAM_ID" ]]; then
  echo "请先编辑本脚本或通过环境变量传入 DEVICE_UDID 与 TEAM_ID："
  echo "  IPA_PATH=./VideoScribe-V1.0.1-unsigned.ipa DEVICE_UDID=xxxx TEAM_ID=xxxx ./scripts/mac_auto_resign.sh"
  exit 1
fi

if [[ ! -f "$IPA_PATH" ]]; then
  echo "❌ 找不到 IPA 文件：$IPA_PATH"
  exit 1
fi

CERT_SHA="$(python3 - "$TEAM_ID" <<'PY'
import subprocess, re, sys
team = sys.argv[1]
out = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
shas = re.findall(r'\)\s+([0-9A-F]{40})\s+"Apple Development:', out)
pem = subprocess.check_output(["security", "find-certificate", "-a", "-Z", "-p"], text=True)
for sha in shas:
    for b in pem.split("SHA-1 hash: ")[1:]:
        if b.startswith(sha):
            m = re.search(r'(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)', b, re.S)
            if m:
                subj = subprocess.check_output(["openssl", "x509", "-noout", "-subject"], input=m.group(1), text=True)
                if f"OU={team}" in subj or f"OU = {team}" in subj:
                    print(sha)
                    sys.exit(0)
PY
)"

if [[ -z "$CERT_SHA" ]]; then
  echo "❌ 钥匙串未找到 Team=$TEAM_ID 的 Apple Development 证书，请先在 Xcode 登录该 Apple ID。"
  exit 1
fi

TMP_DIR="$(mktemp -d /tmp/vs_oss_resign.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

PROBE_DIR="$TMP_DIR/probe"
mkdir -p "$PROBE_DIR/Probe.xcodeproj"
cat > "$PROBE_DIR/main.m" <<'EOF'
#import <UIKit/UIKit.h>
int main(int argc, char * argv[]) { return 0; }
EOF
cat > "$PROBE_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Probe</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Probe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
</dict></plist>
EOF
cat > "$PROBE_DIR/Probe.xcodeproj/project.pbxproj" <<'EOF'
// !$*UTF8*$!
{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {
  111111111111111111111101 = {isa = PBXBuildFile; fileRef = 111111111111111111111102; };
  111111111111111111111102 = {isa = PBXFileReference; lastKnownFileType = sourcecode.c.objc; path = main.m; sourceTree = "<group>"; };
  111111111111111111111103 = {isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; };
  111111111111111111111104 = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Probe.app; sourceTree = BUILT_PRODUCTS_DIR; };
  111111111111111111111105 = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (111111111111111111111101,); runOnlyForDeploymentPostprocessing = 0; };
  111111111111111111111106 = {isa = PBXGroup; children = (111111111111111111111102, 111111111111111111111103, 111111111111111111111107); sourceTree = "<group>"; };
  111111111111111111111107 = {isa = PBXGroup; children = (111111111111111111111104,); name = Products; sourceTree = "<group>"; };
  111111111111111111111108 = {isa = PBXNativeTarget; buildConfigurationList = 11111111111111111111110B; buildPhases = (111111111111111111111105,); buildRules = (); dependencies = (); name = Probe; productName = Probe; productReference = 111111111111111111111104; productType = "com.apple.product-type.application"; };
  111111111111111111111109 = {isa = PBXProject; attributes = { BuildIndependentTargetsInParallel = 1; LastUpgradeCheck = 1600; TargetAttributes = { 111111111111111111111108 = { ProvisioningStyle = Automatic; }; }; }; buildConfigurationList = 11111111111111111111110A; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base); mainGroup = 111111111111111111111106; productRefGroup = 111111111111111111111107; projectDirPath = ""; projectRoot = ""; targets = (111111111111111111111108,); };
  11111111111111111111110A = {isa = XCConfigurationList; buildConfigurations = (11111111111111111111110C,); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
  11111111111111111111110B = {isa = XCConfigurationList; buildConfigurations = (11111111111111111111110D,); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
  11111111111111111111110C = {isa = XCBuildConfiguration; buildSettings = { IPHONEOS_DEPLOYMENT_TARGET = 18.0; SDKROOT = iphoneos; }; name = Debug; };
  11111111111111111111110D = {isa = XCBuildConfiguration; buildSettings = { CODE_SIGN_STYLE = Automatic; INFOPLIST_FILE = Info.plist; PRODUCT_NAME = Probe; TARGETED_DEVICE_FAMILY = "1,2"; }; name = Debug; };
}; rootObject = 111111111111111111111109; }
EOF

echo "正在获取官方 7 天描述文件..."
xcodebuild -project "$PROBE_DIR/Probe.xcodeproj" -target Probe -configuration Debug -sdk iphoneos \
  -destination "id=$DEVICE_UDID" -allowProvisioningUpdates CODE_SIGN_STYLE=Automatic \
  DEVELOPMENT_TEAM="$TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" SYMROOT="$TMP_DIR/build" build >/dev/null

PROFILE_PATH="$TMP_DIR/build/Debug-iphoneos/Probe.app/embedded.mobileprovision"
security cms -D -i "$PROFILE_PATH" > "$TMP_DIR/profile.plist" 2>/dev/null
python3 -c 'import plistlib,sys; p=plistlib.load(open(sys.argv[1],"rb")); plistlib.dump(p["Entitlements"], open(sys.argv[2],"wb"))' "$TMP_DIR/profile.plist" "$TMP_DIR/entitlements.plist"

unzip -q "$IPA_PATH" -d "$TMP_DIR/unpacked"
APP_PATH="$(find "$TMP_DIR/unpacked/Payload" -maxdepth 1 -name '*.app' -type d | head -n 1)"
rm -rf "$APP_PATH/PlugIns"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP_PATH/Info.plist"
cp "$PROFILE_PATH" "$APP_PATH/embedded.mobileprovision"
if [[ -d "$APP_PATH/Frameworks" ]]; then
  find "$APP_PATH/Frameworks" \( -name "*.framework" -o -name "*.dylib" \) -print0 | while IFS= read -r -d '' item; do
    codesign --force --sign "$CERT_SHA" --timestamp=none "$item" >/dev/null 2>&1
  done
fi
codesign --force --sign "$CERT_SHA" --entitlements "$TMP_DIR/entitlements.plist" --timestamp=none "$APP_PATH" >/dev/null 2>&1

echo "正在向设备原地覆盖安装..."
xcrun devicectl device install app --device "$DEVICE_UDID" "$APP_PATH"
echo "✅ 续签并安装成功！"
