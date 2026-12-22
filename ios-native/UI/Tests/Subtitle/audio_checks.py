"""Validate the real decoded audio clock and head/middle/tail against the original."""
import array
import json
import math
import subprocess
import sys

def read(path):
    probe = json.loads(subprocess.check_output(["ffprobe","-v","error","-of","json",
        "-show_entries","stream=codec_type,start_time",path]))
    streams = {s["codec_type"]: float(s.get("start_time",0)) for s in probe["streams"]}
    pcm = array.array("h")
    pcm.frombytes(subprocess.check_output(["ffmpeg","-v","error","-i",path,
        "-map","0:a:0","-ac","1","-ar","8000","-f","s16le","-"]))
    return streams["audio"]-streams["video"], pcm

old_start, old = read(sys.argv[1])
new_start, new = read(sys.argv[2])
def correlations():
    for fraction in (0.05,0.48,0.88):
        i = int(len(old)*fraction)
        a,b = old[i:i+400], new[i:i+400]
        yield sum(x*y for x,y in zip(a,b))/math.sqrt(sum(x*x for x in a)*sum(y*y for y in b))
values = list(correlations())
delta = abs(len(old)-len(new))/8000
print("audio start offset change=%.4fs, decoded duration delta=%.4fs, head/middle/tail correlations=%s" %
      (abs(old_start-new_start),delta,"/".join("%.3f"%x for x in values)))
assert abs(old_start-new_start) <= .05 and delta <= .05 and min(values) > .90
