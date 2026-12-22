#!/bin/bash
set -euo pipefail
# Use a dedicated simulator with the staged screenshot as its newest photo. This stages test-only
# files and switches microphone permission for this test app on that simulator.
sim="${1:?Pass a dedicated simulator UDID}"
picture="${2:?Pass the fixed screenshot containing 新媒体助手、现场录音、图片提文案}"
test_dir="$(cd "$(dirname "$0")" && pwd -P)"
ios="$(cd "$test_dir/../.." && pwd -P)"
output="$(mktemp -d -t videoscribe-capture-ui)"
printf 'Capture UI evidence: %s\n' "$output"
id=com.videoscribe.private.local
codec="${CAPTURE_FFMPEG:-/Applications/Shotcut.app/Contents/MacOS/ffmpeg}"
xcrun simctl bootstatus "$sim" -b
common=(-project "$ios/VideoScribe.xcodeproj" -scheme UpgradeChecks -destination "id=$sim" -derivedDataPath "$output/build" -parallel-testing-enabled NO)
xcodebuild -quiet -jobs 2 "${common[@]}" build-for-testing
xcrun simctl install "$sim" "$output/build/Build/Products/Debug-iphonesimulator/VideoScribe.app"
documents="$(xcrun simctl get_app_container "$sim" "$id" data)/Documents"
mkdir -p "$documents/CaptureRecordings"
"$codec" -y -loglevel error -loop 1 -i "$picture" -t 2 -vf 'scale=trunc(iw/2)*2:trunc(ih/2)*2' -r 10 -threads 2 -c:v libx264 -pix_fmt yuv420p "$output/review.mp4"
cp "$output/review.mp4" "$documents/review.mp4"
afconvert -f caff -d LEI16@16000 "$ios/Transcription/Tests/Fixtures/fleurs-zh.wav" "$output/recovery.caf"
valid="$documents/CaptureRecordings/$(uuidgen)"
broken="$documents/CaptureRecordings/$(uuidgen)"
cp "$output/recovery.caf" "$valid.caf"
touch "$valid.pending"
printf 'invalid-header' > "$broken.caf"
touch "$broken.pending"
python3 - "$documents/ToolRecords" <<'PYDATA'
from pathlib import Path
import json, time, uuid, sys
identifier = str(uuid.uuid4()).upper()
root = Path(sys.argv[1]) / identifier
root.mkdir(parents=True)
(root / "record.json").write_text(json.dumps(dict(id=identifier, date=time.time()-978307200,
    title="损坏识字验收样本", kind="textImage", filename="result.vocr"), ensure_ascii=False))
(root / "result.vocr").write_bytes(b"intentionally corrupt test record")
PYDATA
xcrun simctl addmedia "$sim" "$picture"
xcrun simctl privacy "$sim" revoke microphone "$id"
xcodebuild -quiet "${common[@]}" -only-testing:VideoScribeUITests/CaptureUITests/testDeniedMicrophoneHasActionableError -resultBundlePath "$output/denied.xcresult" test-without-building
xcrun simctl privacy "$sim" grant microphone "$id"
xcodebuild -quiet "${common[@]}" -only-testing:VideoScribeUITests/CaptureUITests -skip-testing:VideoScribeUITests/CaptureUITests/testDeniedMicrophoneHasActionableError -resultBundlePath "$output/granted.xcresult" test-without-building

