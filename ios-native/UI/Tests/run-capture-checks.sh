#!/bin/bash
set -euo pipefail
# Arguments are a real Chinese screenshot, the brief image directory and the
# historical screenshot directory. Neither the images nor recognized text leave this machine.
test_dir="$(cd "$(dirname "$0")" && pwd -P)"
ios_dir="$(cd "$test_dir/../.." && pwd -P)"
root="$(cd "$ios_dir/.." && pwd -P)"
: "${1:?Supply a screenshot containing 新媒体助手、现场录音、图片提文案}"
: "${2:?Supply the brief image directory listed in the manifest}"
: "${3:?Supply the historical upgrade-evidence directory}"
scratch="$(mktemp -d -t v07-capture)"
trap 'rm -rf "$scratch"' EXIT
codec="${CAPTURE_FFMPEG:-/Applications/Shotcut.app/Contents/MacOS/ffmpeg}"
afconvert -f caff -d LEI16@16000 "$ios_dir/Transcription/Tests/Fixtures/fleurs-zh.wav" "$scratch/sample.caf"
swiftc -parse-as-library "$ios_dir/UI/CaptureTools.swift" "$test_dir/CaptureChecks.swift" -o "$scratch/capture-checks"
"$scratch/capture-checks" "$1" "$codec" "$scratch/sample.caf"
swiftc -parse-as-library "$ios_dir/UI/CaptureTools.swift" "$test_dir/RealOCRChecks.swift" -o "$scratch/real-ocr"
"$scratch/real-ocr" "$root/evidence/capture/real-image-manifest.json" "$2" "$3"
