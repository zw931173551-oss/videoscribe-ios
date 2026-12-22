#!/bin/bash
set -eu -o pipefail
tests=$(cd "$(dirname "$0")" && pwd)
ios=$(cd "$tests/../../.." && pwd)
cache=${VIDEO_SCRIBE_TEST_FRAMEWORKS_DIR:?Set to the pinned macOS framework cache used by Transcription/Tests/run.sh}
report=${1:?Pass a new evidence directory}
mkdir "$report"
scratch=$(mktemp -d -t videoscribe-audio-tests)
trap 'rm -rf "$scratch"' EXIT
model="$ios/Transcription/Models/sherpa-onnx-spleeter-2stems-fp16"
swiftc -O -parse-as-library -F "$cache/sherpa-onnx.xcframework/macos-arm64_x86_64" \
    -F "$cache/onnxruntime.xcframework/macos-arm64_x86_64" -framework SherpaOnnxC \
    -framework onnxruntime -framework Accelerate -framework CoreML -lc++ \
    "$ios/UI/AudioTools.swift" "$tests/AudioToolChecks.swift" -o "$scratch/check" > "$report/build.log" 2>&1
python3 "$tests/generate-fixtures.py" "$scratch" "$ios/Transcription/Tests/Fixtures/fleurs-zh.wav"
ffmpeg -v error -f lavfi -i color=black:s=160x90:d=1 -an -c:v mpeg4 "$scratch/silent.mp4"
ffmpeg -v error -f lavfi -i color=blue:s=160x90:r=5:d=18 -i "$scratch/music.wav" -c:v mpeg4 -c:a aac -b:a 192k -shortest "$scratch/stereo.mp4"
ffmpeg -v error -f lavfi -i sine=frequency=310:sample_rate=48000:duration=180 -c:a aac "$scratch/long-mono.m4a"
ffmpeg -v error -f lavfi -i color=black:r=5:s=160x90:d=4 -itsoffset 1 -f lavfi -i sine=frequency=420:duration=1 -c:a aac -c:v mpeg4 "$scratch/gap.mp4"
run() {
    /usr/bin/time -l "$scratch/check" "$scratch" "$1" "$2" "$model" "${@:3}" >> "$report/checks.log" 2>&1
}
run silent.mp4 original silent-result.m4a 没有音轨
run absent.mp4 original missing-result.m4a 无法读取
run long-mono.m4a occupied occupied.m4a
run gap.mp4 original gap-original.m4a
run long-mono.m4a original long-original.m4a
run stereo.mp4 original stereo-original.m4a
run stereo.mp4 music stereo-music.m4a
run room.wav music room-music.m4a
run weak.wav music weak-music.m4a
run long-mono.m4a cancel canceled.m4a
run long-mono.m4a music long-music.m4a
"$scratch/check" "$scratch" stereo.mp4 music "$scratch/absent-model" no-model.m4a 模型缺失 >> "$report/checks.log" 2>&1
mkdir "$scratch/corrupt-model"
printf invalid > "$scratch/corrupt-model/vocals.fp16.onnx"
printf invalid > "$scratch/corrupt-model/accompaniment.fp16.onnx"
"$scratch/check" "$scratch" stereo.mp4 music "$scratch/corrupt-model" corrupt.m4a 模型损坏 >> "$report/checks.log" 2>&1
python3 "$tests/score-fixtures.py" "$scratch" | tee "$report/quality.log"
mkdir "$report/listening"
for name in stereo-original stereo-music stereo-music.vocals room-music room-music.vocals weak-music weak-music.vocals; do cp "$scratch/$name.m4a" "$report/listening/"; done
for name in room weak; do ffmpeg -v error -i "$scratch/$name.wav" -c:a aac "$report/listening/$name-original.m4a"; done
grep -E 'PASS|maximum resident set size' "$report/checks.log"
