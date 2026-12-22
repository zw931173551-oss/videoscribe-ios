#!/bin/sh
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ios_dir=$(CDPATH= cd -- "$script_dir/../.." && pwd)
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/video-scribe-public-link.XXXXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT HUP INT TERM
cat "$ios_dir/UI/VideoToolContracts.swift" "$ios_dir/Downloader/NativePlatformDownloader.swift" "$script_dir/PublicLinkRegression.swift" > "$work_dir/PublicLinkCheck.swift"
swiftc -parse-as-library -D DEBUG "$work_dir/PublicLinkCheck.swift" -o "$work_dir/check"
VIDEO_SCRIBE_DIAGNOSTIC=1 "$work_dir/check"
