#!/bin/sh
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ios_dir=$(CDPATH= cd -- "$script_dir/../.." && pwd)
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/video-scribe-download-check.XXXXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT HUP INT TERM
cat "$ios_dir/UI/VideoToolContracts.swift" "$ios_dir/Downloader/NativePlatformDownloader.swift" "$script_dir/DownloadRegression.swift" > "$work_dir/Checks.swift"
swiftc -parse-as-library "$work_dir/Checks.swift" -o "$work_dir/checks"
"$work_dir/checks" "${1:?Pass the path to the authorized public sample MP4}"
