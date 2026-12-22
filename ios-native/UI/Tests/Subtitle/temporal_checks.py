"""Measure frame-to-frame residual error after accounting for actual scene motion / cuts."""
import pathlib
import subprocess
import sys
from PIL import Image
folder = pathlib.Path(sys.argv[1])
ref = Image.open(folder/"clean-0.png")
w,h = ref.size
result = subprocess.check_output(["ffmpeg","-v","error","-i",str(folder/"output.mov"),
                                 "-map","0:v:0","-f","rawvideo","-pix_fmt","rgb24","-"])
roi = (round(w*.08),round(h*.49),round(w*.92),round(h*.92))
last = None
deltas = []
for n in range(2,10):
    stride = w*h*3
    frame = Image.frombytes("RGB",(w,h),result[n*stride:(n+1)*stride]).crop(roi).convert("L")
    clean = Image.open(folder/f"clean-{n}.png").crop(roi).convert("L")
    residual = [a-b for a,b in zip(frame.tobytes(),clean.tobytes())]
    if last is not None:
        deltas.append(sum(abs(a-b) for a,b in zip(residual,last))/len(residual))
    last = residual
print(f"fixture={folder.name} worst_frame_to_frame_residual_luma_MAE={max(deltas):.3f}")
assert max(deltas) < 7
