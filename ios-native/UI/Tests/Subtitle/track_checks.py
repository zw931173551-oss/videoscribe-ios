"""Confirm the native export preserves both original AAC tracks and their timing."""
import json
import subprocess
import sys


def tracks(path):
    command = [
        "ffprobe", "-v", "error", "-select_streams", "a",
        "-show_entries",
        "stream=codec_name,sample_rate,channels,start_time,duration:stream_tags=language:stream_disposition=default",
        "-of", "json", path,
    ]
    return json.loads(subprocess.check_output(command))["streams"]


source, output = sys.argv[1:]
before, after = tracks(source), tracks(output)
assert len(before) == len(after) == 2, (before, after)
assert [item["tags"]["language"] for item in before] == ["eng", "fra"], before
assert [item["disposition"]["default"] for item in before] == [1, 0], before
assert float(before[1]["start_time"]) > 0.1, before
for original, result in zip(before, after):
    for key in ("codec_name", "sample_rate", "channels", "tags", "disposition"):
        assert original[key] == result[key], (key, original, result)
    for key in ("start_time", "duration"):
        assert abs(float(original[key]) - float(result[key])) < 0.002, (key, original, result)


def hashes(path, codec):
    return subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", path, "-map", "0:a",
        "-c:a", codec, "-f", "streamhash", "-",
    ])


assert hashes(source, "copy") == hashes(output, "copy"), "AAC packets changed"
assert hashes(source, "pcm_s16le") == hashes(output, "pcm_s16le"), "Decoded PCM changed"
print("PASS ordered audio tracks, language, default flags, start/duration, AAC and decoded PCM")
