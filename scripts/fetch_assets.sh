#!/usr/bin/env bash
set -euo pipefail

DEFAULT_ARCHIVE_SHA256="0b4d0e9e44117b766b14926d08ca5afccc2220b228d6dcb21467eb5fef60d237"
ARCHIVE_PATH=""
RELEASE_URL=""
EXPECTED_SHA256="$DEFAULT_ARCHIVE_SHA256"
SKIP_SHA=0

usage() {
  cat <<'EOF'
Usage:
  ./scripts/fetch_assets.sh --archive <path/to/VideoScribe-V1.0.0-models-and-vendor.tar.gz> [--sha256 <hash> | --skip-sha256]
  ./scripts/fetch_assets.sh --release-url <https://.../VideoScribe-V1.0.0-models-and-vendor.tar.gz> [--sha256 <hash> | --skip-sha256]

Restores local models and prebuilt XCFrameworks into ios-native/Transcription/.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive)
      ARCHIVE_PATH="${2:-}"
      shift 2
      ;;
    --release-url)
      RELEASE_URL="${2:-}"
      shift 2
      ;;
    --sha256)
      EXPECTED_SHA256="${2:-}"
      shift 2
      ;;
    --skip-sha256)
      SKIP_SHA=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_FILE=""
cleanup() {
  if [[ -n "$TMP_FILE" && -f "$TMP_FILE" ]]; then
    rm -f "$TMP_FILE"
  fi
}
trap cleanup EXIT

if [[ -n "$ARCHIVE_PATH" && -n "$RELEASE_URL" ]]; then
  echo "ERROR: Specify only one of --archive or --release-url." >&2
  exit 1
fi

if [[ -n "$RELEASE_URL" ]]; then
  TMP_FILE="$(mktemp -t videoscribe-assets.XXXXXX.tar.gz)"
  echo "Downloading Release assets from: $RELEASE_URL"
  curl -fL --retry 3 --progress-bar "$RELEASE_URL" -o "$TMP_FILE"
  ARCHIVE_PATH="$TMP_FILE"
fi

if [[ -z "$ARCHIVE_PATH" ]]; then
  usage
  exit 1
fi

if [[ ! -f "$ARCHIVE_PATH" ]]; then
  echo "ERROR: Archive not found: $ARCHIVE_PATH" >&2
  exit 1
fi

if [[ "$SKIP_SHA" -eq 0 && -n "$EXPECTED_SHA256" ]]; then
  echo "Verifying SHA-256..."
  ACTUAL_SHA256="$(shasum -a 256 "$ARCHIVE_PATH" | awk '{print $1}')"
  if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
    echo "ERROR: SHA-256 mismatch!" >&2
    echo "  expected: $EXPECTED_SHA256" >&2
    echo "  actual:   $ACTUAL_SHA256" >&2
    exit 1
  fi
  echo "SHA-256 OK: $ACTUAL_SHA256"
fi

echo "Extracting assets into: $REPO_ROOT"
tar -xzf "$ARCHIVE_PATH" -C "$REPO_ROOT"

REQUIRED=(
  "ios-native/Transcription/Models/model.int8.onnx"
  "ios-native/Transcription/Models/tokens.txt"
  "ios-native/Transcription/Models/migan_v2_512.mlmodelc"
  "ios-native/Transcription/Models/sherpa-onnx-spleeter-2stems-fp16/accompaniment.fp16.onnx"
  "ios-native/Transcription/Models/sherpa-onnx-spleeter-2stems-fp16/vocals.fp16.onnx"
  "ios-native/Transcription/Vendor/onnxruntime.xcframework"
  "ios-native/Transcription/Vendor/sherpa-onnx.xcframework"
)

for rel in "${REQUIRED[@]}"; do
  if [[ ! -e "$REPO_ROOT/$rel" ]]; then
    echo "ERROR: Missing expected asset after extract: $rel" >&2
    exit 1
  fi
done

echo "SUCCESS: All models and XCFrameworks restored cleanly."
