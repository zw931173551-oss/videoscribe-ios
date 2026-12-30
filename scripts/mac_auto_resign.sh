#!/bin/bash
set -euo pipefail

# ==============================================================================
# VideoScribe（自媒体助手）Mac 官方 Xcode 通道一键免密续签模板脚本
# 适用场景：免费个人 Apple ID（7 天签名），无需 SideStore / LocalDevVPN
# 说明：免费个人账号默认剥离系统分享扩展（ShareExtension），避免超出 3 应用上限
# ==============================================================================

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export LC_ALL="en_US.UTF-8"

IPA_PATH="${IPA_PATH:-./VideoScribe-V1.0.1-unsigned.ipa}"
DEVICE_UDID="${DEVICE_UDID:-YOUR_IPHONE_UDID}"
TEAM_ID="${TEAM_ID:-YOUR_TEAM_ID}"
BUNDLE_ID="${BUNDLE_ID:-com.videoscribe.local.${TEAM_ID}}"

if [[ "$DEVICE_UDID" == "YOUR_IPHONE_UDID" || "$TEAM_ID" == "YOUR_TEAM_ID" ]]; then
  echo "请先通过环境变量传入参数或编辑脚本顶部变量："
  echo "  IPA_PATH=./VideoScribe-V1.0.1-unsigned.ipa DEVICE_UDID=你的UDID TEAM_ID=你的TeamID ./scripts/mac_auto_resign.sh"
  exit 1
fi

if [[ ! -f "$IPA_PATH" ]]; then
  echo "❌ 找不到 IPA 文件：$IPA_PATH"
  exit 1
fi

find_cert_sha() {
  python3 - "$1" "${2:-}" <<'PY'
import hashlib, plistlib, re, subprocess, sys
team, prof_path = sys.argv[1], sys.argv[2]
out = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"]).decode("utf-8", "replace")
valid_shas = re.findall(r'\)\s+([0-9A-F]{40})\s+"Apple Development:', out)
if not valid_shas:
    sys.exit(1)
if prof_path:
    try:
        with open(prof_path, "rb") as f:
            prof = plistlib.load(f)
        prof_shas = {hashlib.sha1(c).hexdigest().upper() for c in prof.get("DeveloperCertificates", [])}
        for sha in valid_shas:
            if sha in prof_shas:
                print(sha); sys.exit(0)
    except Exception:
        pass
pem = subprocess.check_output(["security", "find-certificate", "-a", "-Z", "-p"]).decode("utf-8", "replace")
sha_to_pem = {}
for b in pem.split("SHA-1 hash: ")[1:]:
    first = b.splitlines()[0].strip().upper()
    m = re.search(r'(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)', b, re.S)
    if m and first not in sha_to_pem:
        sha_to_pem[first] = m.group(1)
ou_re = re.compile(rf'(?:^|[/,])\s*OU\s*=\s*{re.escape(team)}(?:$|[/,])')
for sha in valid_shas:
    cpem = sha_to_pem.get(sha)
    if not cpem:
        continue
    subj = subprocess.check_output(["openssl", "x509", "-noout", "-subject"], input=cpem.encode("utf-8")).decode("utf-8", "replace")
    if ou_re.search(subj):
        print(sha); sys.exit(0)
sys.exit(1)
PY
}

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vs_oss_resign.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM HUP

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
if ! xcodebuild -project "$PROBE_DIR/Probe.xcodeproj" -target Probe -configuration Debug -sdk iphoneos \
  -destination "id=$DEVICE_UDID" -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  SYMROOT="$TMP_DIR/build" build >"$TMP_DIR/xcodebuild.log" 2>&1; then
  echo "❌ 获取描述文件失败："
  tail -n 20 "$TMP_DIR/xcodebuild.log"
  exit 1
fi

PROFILE_PATH="$TMP_DIR/build/Debug-iphoneos/Probe.app/embedded.mobileprovision"
[[ -f "$PROFILE_PATH" ]] || { echo "❌ 未生成 embedded.mobileprovision"; exit 1; }
security cms -D -i "$PROFILE_PATH" > "$TMP_DIR/profile.plist" 2>"$TMP_DIR/cms.log" || { cat "$TMP_DIR/cms.log"; exit 1; }
python3 -c 'import plistlib,sys; p=plistlib.load(open(sys.argv[1],"rb")); plistlib.dump(p["Entitlements"], open(sys.argv[2],"wb"))' "$TMP_DIR/profile.plist" "$TMP_DIR/entitlements.plist"

CERT_SHA="$(find_cert_sha "$TEAM_ID" "$TMP_DIR/profile.plist" 2>/dev/null || true)"
if [[ -z "$CERT_SHA" ]]; then
  echo "❌ 钥匙串未找到匹配 Team=$TEAM_ID 的有效 Apple Development 证书，请先在 Xcode 登录该 Apple ID。"
  exit 1
fi

unzip -q "$IPA_PATH" -d "$TMP_DIR/unpacked"
APP_PATH="$(find "$TMP_DIR/unpacked/Payload" -maxdepth 1 -name '*.app' -type d | head -n 1 || true)"
[[ -n "$APP_PATH" && -d "$APP_PATH" ]] || { echo "❌ IPA 内未找到 .app"; exit 1; }

# 免费个人账号默认剥离 ShareExtension 以避免占用额外 App ID 槽位
rm -rf "$APP_PATH/PlugIns"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP_PATH/Info.plist"
cp "$PROFILE_PATH" "$APP_PATH/embedded.mobileprovision"
if [[ -d "$APP_PATH/Frameworks" ]]; then
  while IFS= read -r -d '' item; do
    codesign --force --sign "$CERT_SHA" --timestamp=none "$item" >"$TMP_DIR/codesign.log" 2>&1 || { tail -n 15 "$TMP_DIR/codesign.log"; exit 1; }
  done < <(find "$APP_PATH/Frameworks" \( -name "*.framework" -o -name "*.dylib" \) -print0)
fi
codesign --force --sign "$CERT_SHA" --entitlements "$TMP_DIR/entitlements.plist" --timestamp=none "$APP_PATH" >"$TMP_DIR/codesign.log" 2>&1 || { tail -n 15 "$TMP_DIR/codesign.log"; exit 1; }

echo "正在向设备原地覆盖安装..."
xcrun devicectl device install app --device "$DEVICE_UDID" --timeout 180 "$APP_PATH"
echo "✅ 续签并安装成功！"
