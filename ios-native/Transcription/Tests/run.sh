#!/bin/bash
set -euo pipefail

tests_dir="$(cd "$(dirname "$0")" && pwd -P)"
transcription_dir="$(cd "$tests_dir/.." && pwd -P)"
ios_dir="$(cd "$transcription_dir/.." && pwd -P)"
cache_dir="${VIDEO_SCRIBE_TEST_CACHE:-$tests_dir/.cache}"
fixture="$tests_dir/Fixtures/fleurs-zh.wav"
models="$transcription_dir/Models"
mkdir -p "$cache_dir"

sha_check() {
  local path="$1" expected="$2" actual
  [[ -f "$path" ]] || { echo "Missing required test file: $path" >&2; return 1; }
  actual="$(shasum -a 256 "$path" | awk '{print $1}')"
  [[ "$actual" == "$expected" ]] || { echo "SHA-256 mismatch: $path" >&2; return 1; }
}

fetch_pinned() {
  local file="$1" expected="$2" url="$3" staging
  if [[ ! -f "$file" ]]; then
    if [[ "${VIDEO_SCRIBE_TEST_OFFLINE:-0}" == "1" ]]; then
      echo "Missing cached test dependency in offline mode: $file" >&2
      return 1
    fi
    staging="$file.download-$$"
    echo "Downloading pinned macOS test dependency: $(basename "$file")"
    curl --fail --location --silent --show-error --retry 1 --connect-timeout 10 --max-time 90 -o "$staging" "$url"
    sha_check "$staging" "$expected"
    # Only this uniquely created staging file is moved; existing files stay untouched.
    mv -n "$staging" "$file"
  fi
  sha_check "$file" "$expected"
}

sha_check "$fixture" "a72c0b59fdba80850552af7991de07f9f4940846d2d70f0890eeb153c40f164b"
sha_check "$models/model.int8.onnx" "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"
sha_check "$models/tokens.txt" "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"
[[ -f "$models/MODEL_LICENSE" ]] || { echo "Model license missing" >&2; exit 1; }

# This is a newly-created scratch directory; no existing user data is touched.
scratch="$(mktemp -d -t videoscribe-transcription-check)"
trap 'rm -rf "$scratch"' EXIT
frameworks_dir="${VIDEO_SCRIBE_TEST_FRAMEWORKS_DIR:-$cache_dir/frameworks}"
if [[ -d "$frameworks_dir/sherpa-onnx.xcframework" && -d "$frameworks_dir/onnxruntime.xcframework" ]]; then
  sherpa_framework="$frameworks_dir/sherpa-onnx.xcframework/macos-arm64_x86_64"
  onnx_framework="$frameworks_dir/onnxruntime.xcframework/macos-arm64_x86_64"
else
  sherpa_archive="$cache_dir/sherpa-onnx-v2.0.1-macos-static.xcframework.zip"
  onnx_archive="$cache_dir/onnxruntime-macos-static-1.28.2.xcframework.zip"
  fetch_pinned "$sherpa_archive" "3c378789ebcbf3b1fb2e7cf0c58dae8e5629001598148aee2edd4494dc939a27" \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.1-macos-static.xcframework.zip"
  fetch_pinned "$onnx_archive" "cb0b0bec912c77229517c463e28a3fac9674c521f9599919efff1ef2b42f3da0" \
    "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-macos-static-xcframework-1.28.2.xcframework.zip"
  mkdir -p "$scratch/sherpa" "$scratch/onnx"
  ditto -x -k "$sherpa_archive" "$scratch/sherpa"
  ditto -x -k "$onnx_archive" "$scratch/onnx"
  sherpa_framework="$scratch/sherpa/sherpa-onnx.xcframework/macos-arm64_x86_64"
  onnx_framework="$scratch/onnx/onnxruntime.xcframework/macos-arm64_x86_64"
fi
[[ -d "$sherpa_framework/SherpaOnnxC.framework" && -d "$onnx_framework/onnxruntime.framework" ]] || {
  echo "Pinned archives did not contain the expected macOS frameworks" >&2; exit 1;
}
sha_check "$sherpa_framework/SherpaOnnxC.framework/Versions/A/SherpaOnnxC" "6e50ace276938c643bb30c24a770d0a61839c474ed4cee2c34376a2ed92f16c7"
sha_check "$sherpa_framework/SherpaOnnxC.framework/Versions/A/Headers/sherpa-onnx/c-api/c-api.h" "5698f38ba09ad2bdf085c56a6cbbd7741acf15e25f4ce5c7097b9702cadf437f"
sha_check "$sherpa_framework/SherpaOnnxC.framework/Versions/A/Modules/module.modulemap" "b8a4f253774183fa531116df4772eca938f310908745e1be1e01d67eb1288ab2"
sha_check "$onnx_framework/onnxruntime.framework/Versions/A/onnxruntime" "f2cea3bcf630a6c54917a3946a94ed0d36ed07b87202b3c0db6eb49372f5da6d"

compile_and_run() {
  local checks="$1" executable="$2"
  shift 2
  # Concatenation permits tests to access private helpers without changing the
  # production app's public API; the temporary source is discarded afterwards.
  cat "$ios_dir/UI/VideoToolContracts.swift" \
      "$transcription_dir/SherpaSenseVoiceTranscriber.swift" \
      "$tests_dir/$checks" > "$scratch/$executable.swift"
  swiftc -parse-as-library -F "$sherpa_framework" -F "$onnx_framework" \
    -framework SherpaOnnxC -framework onnxruntime -framework Accelerate \
    -framework CoreML -lc++ "$scratch/$executable.swift" -o "$scratch/$executable"
  "$scratch/$executable" "$@"
}

compile_and_run SafetyChecks.swift safety-checks
compile_and_run FixtureTranscriptionChecks.swift fixture-checks "$fixture" "$models"

swiftc -parse-as-library "$ios_dir/UI/VideoToolContracts.swift" \
  "$transcription_dir/SystemSpeechTranscriber.swift" "$tests_dir/SummaryChecks.swift" \
  -o "$scratch/summary-checks"
"$scratch/summary-checks"
