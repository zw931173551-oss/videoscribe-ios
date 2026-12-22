#!/bin/bash
set -euo pipefail
tests="$(cd "$(dirname "$0")" && pwd -P)"
ui="$(cd "$tests/../.." && pwd -P)"
if [[ -n "${SUBTITLE_TEST_OUTPUT:-}" ]]; then
  mkdir -p "$SUBTITLE_TEST_OUTPUT"
  work="$(mktemp -d "$SUBTITLE_TEST_OUTPUT/session.XXXXXXXX")"
else
  work="$(mktemp -d -t subtitle-check)"
  trap 'rm -rf "$work"' EXIT
fi
printf 'Outputs %s\n' "$work"
python="${SUBTITLE_TEST_PYTHON:-python3}"
swiftc -O "$ui/SubtitleTools.swift" "$ui/SubtitleAutoV9Engine.swift" "$ui/MiganCoreMLEngine.swift" "$ui/SubtitleShotAndUISegmenter.swift" "$ui/SubtitlePillDeScrim.swift" "$tests/Checks.swift" -o "$work/check"
swiftc "$ui/SubtitleTools.swift" "$ui/SubtitleAutoV9Engine.swift" "$ui/MiganCoreMLEngine.swift" "$ui/SubtitleShotAndUISegmenter.swift" "$ui/SubtitlePillDeScrim.swift" "$tests/SelectionChecks.swift" -o "$work/selection"
"$work/selection"
cat > "$work/typecheck-stubs.swift" <<'SWIFT'
import SwiftUI
import PhotosUI

struct MovieSourceButtons: View {
    @Binding var albumSelection: PhotosPickerItem?
    let openFiles: () -> Void
    var body: some View { EmptyView() }
}

struct ImportedMovie {
    let url: URL
    let originalName: String
    static func loadFromAlbum(_ item: PhotosPickerItem) async throws -> Self { fatalError() }
}
SWIFT
xcrun --sdk iphonesimulator swiftc -typecheck -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target arm64-apple-ios18.1-simulator "$work/typecheck-stubs.swift" "$ui/SubtitleTools.swift" "$ui/SubtitleAutoV9Engine.swift" "$ui/MiganCoreMLEngine.swift" "$ui/SubtitleShotAndUISegmenter.swift" "$ui/SubtitlePillDeScrim.swift"
run_set() {
  local kind="$1" mode="$2"
  local n file path
  local -a coordinates
  for n in {1..12}; do
    "$python" "$tests/fixtures.py" "$work/$kind" "$n"
    path="$work/$kind/$n"
    coordinates=()
    if [[ "$kind" == "real-tight" ]]; then
      read -r -a coordinates <<< "$("$python" "$tests/fixtures.py" "$work/$kind" "$n" box)"
    fi
    printf '%s/%s ' "$kind" "$n"
    "$work/check" "$path/input.mp4" "$path/output.mov" "$mode" ${coordinates[@]+"${coordinates[@]}"}
    if [[ -s "$path/output.mov" ]]; then
      "$python" "$tests/fixtures.py" "$work/$kind" "$n" score
      "$python" "$tests/temporal_checks.py" "$path"
      python3 "$tests/audio_checks.py" "$path/input.mp4" "$path/output.mov"
    else
      test -s "$path/preview-only.mov"
      SUBTITLE_TEST_RENDER=preview-only.mov SUBTITLE_DIAGNOSTIC=1 "$python" "$tests/fixtures.py" "$work/$kind" "$n" score
    fi
  done
}
background="${SUBTITLE_TEST_BACKGROUND:-}"
unset SUBTITLE_TEST_BACKGROUND
run_set generated repair
input="$work/generated/3/input.mp4"
printf '1\n00:00:00,000 --> 00:00:01,100\n字幕测试\n' > "$work/sub.srt"
ffmpeg -v error -i "$input" -i "$work/sub.srt" -c copy -c:s mov_text -map 0 -map 1 "$work/soft.mp4"
"$work/check" "$work/soft.mp4" "$work/soft-out.mov" soft
python3 "$tests/audio_checks.py" "$work/soft.mp4" "$work/soft-out.mov"
# Two AAC languages, one default, with a real edit-list offset on the second track.
"$python" - "$work/generated/1" <<'PYTHON' | ffmpeg -v error \
    -f rawvideo -pix_fmt rgb24 -s 320x180 -r 10 -i - \
    -c:v h264_videotoolbox -b:v 1500k -pix_fmt yuv420p "$work/clean.mp4"
import sys
from pathlib import Path
from PIL import Image

folder = Path(sys.argv[1])
for index in range(12):
    with Image.open(folder / f"clean-{index}.png") as frame:
        sys.stdout.buffer.write(frame.tobytes())
PYTHON
ffmpeg -v error -i "$work/generated/1/input.mp4" -itsoffset 0.18 \
    -f lavfi -i sine=frequency=997:duration=0.84 -map 0:v:0 -map 0:a:0 -map 1:a:0 \
    -c:v copy -c:a:0 copy -c:a:1 aac -metadata:s:a:0 language=eng -metadata:s:a:1 language=fra \
    -disposition:a:0 default -disposition:a:1 0 "$work/two-tracks.mp4"
read -r -a box <<< "$("$python" "$tests/fixtures.py" "$work/generated" 1 box)"
"$work/check" "$work/two-tracks.mp4" "$work/two-tracks-restored.mov" original "$work/clean.mp4" "${box[@]}"
"$python" "$tests/track_checks.py" "$work/two-tracks.mp4" "$work/two-tracks-restored.mov"
ffmpeg -v error -i "$input" -map 0:v:0 -c copy "$work/silent.mp4"
"$work/check" "$work/silent.mp4" "$work/silent-out.mov" silent
mkdir -p "$work/rotation/2"
dir="$work/rotation/2"
cp "$work/generated/2"/clean-*.png "$dir/"
ffmpeg -v error -i "$work/generated/2/input.mp4" -vf transpose=clock -c:v h264_videotoolbox -b:v 1600k -c:a copy "$dir/landscape.mp4"
ffmpeg -v error -display_rotation 90 -i "$dir/landscape.mp4" -c copy -map 0 "$dir/input.mp4"
"$work/check" "$dir/input.mp4" "$dir/output.mov" repair
"$python" "$tests/fixtures.py" "$work/rotation" 2 score
for mode in absent preview empty cancel; do "$work/check" "$input" "$work/$mode.mov" "$mode"; done
if [[ -n "$background" ]]; then
  export SUBTITLE_TEST_BACKGROUND="$background"
  run_set real-wide assess
  run_set real-tight assess
  "$work/check" "$work/real-wide/2/input.mp4" "$work/face-risk.mov" face-risk
  "$work/check" "$work/real-wide/7/input.mp4" "$work/motion-risk.mov" motion-risk
fi
if [[ -n "${SUBTITLE_TEST_BACKPLATE:-}" ]]; then
  "$work/check" "$SUBTITLE_TEST_BACKPLATE" "$work/plate-out.mov" backplate
fi
