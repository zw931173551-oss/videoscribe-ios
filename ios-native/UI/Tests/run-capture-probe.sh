#!/bin/bash
set -euo pipefail
sim="${1:?Pass a dedicated simulator UDID}"
picture="${2:?Pass the fixed 新媒体助手 screenshot}"
tests="$(cd "$(dirname "$0")" && pwd -P)"
work="$(mktemp -d -t videoscribe-capture-probe)"
printf 'Simulator failure-probe evidence: %s\n' "$work"
app="$work/CaptureProbe.app"
bundle=local.videoscribe.capture.probe
mkdir "$app"
cat "$tests/../VideoToolContracts.swift" "$tests/../ToolArchive.swift" "$tests/../CaptureTools.swift" "$tests/CaptureSimulatorProbe.swift" > "$work/check.swift"
xcrun --sdk iphonesimulator swiftc -parse-as-library -target arm64-apple-ios18.1-simulator -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" "$work/check.swift" -o "$app/CaptureProbe"
cp "$picture" "$app/screen.png"
afconvert -f caff -d LEI16@16000 "$tests/../../Transcription/Tests/Fixtures/fleurs-zh.wav" "$app/sample.caf"
python3 - "$app/Info.plist" <<'PY'
import pathlib, plistlib, sys
pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(dict(
    CFBundleIdentifier="local.videoscribe.capture.probe",CFBundleExecutable="CaptureProbe",
    CFBundlePackageType="APPL",CFBundleName="CaptureProbe",CFBundleVersion="1",
    CFBundleShortVersionString="1",MinimumOSVersion="16.0",LSRequiresIPhoneOS=True,
    NSMicrophoneUsageDescription="测试麦克风拒绝时的恢复流程",UILaunchScreen={},UIDeviceFamily=[1])))
PY
codesign -f -s - "$app"
xcrun simctl bootstatus "$sim" -b
xcrun simctl install "$sim" "$app"
xcrun simctl privacy "$sim" revoke microphone "$bundle"
documents="$(xcrun simctl get_app_container "$sim" "$bundle" data)/Documents"
for mode in denied ocr; do
    run="$(uuidgen)"
    SIMCTL_CHILD_CAPTURE_PROBE="$mode" SIMCTL_CHILD_CAPTURE_PROBE_RUN="$run" xcrun simctl launch --terminate-running-process "$sim" "$bundle"
    python3 - "$documents/capture-$run.txt" "$work/$mode.txt" "$mode" <<'PY'
from pathlib import Path
import sys, time
report, copy, mode = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
for _ in range(90):
    result = report.read_text() if report.exists() else ""
    if result.endswith("PASS "+mode) or "FAIL " in result:
        copy.write_text(result); print(result)
        sys.exit(0 if result.endswith("PASS "+mode) else 1)
    time.sleep(1)
sys.exit("No terminal report from the simulator")
PY
done

