"""Generate locally authored media with known clean pixels. Requires Pillow and ffmpeg."""
import os
import pathlib
import subprocess
import sys
from PIL import Image, ImageDraw, ImageFont, ImageChops, ImageStat

root = pathlib.Path(sys.argv[1])
index = int(sys.argv[2])
folder = root / str(index)
folder.mkdir(exist_ok=True, parents=True)
w, h = (320, 180) if index % 2 else (180, 320)
font = ImageFont.truetype("/System/Library/Fonts/STHeiti Medium.ttc", 16)
rect = (int(w*.08)+4, int(h*.49)+4, int(w*.92)-4, int(h*.92)-4)
base_video = os.getenv("SUBTITLE_TEST_BACKGROUND")
if len(sys.argv) > 3 and sys.argv[3] == "box":
    probe = ImageDraw.Draw(Image.new("L",(w,h)))
    lines = [probe.textbbox((w*.5,h*.72),"菜单 68 元",font=font,anchor="mm",stroke_width=1)]
    if index%4>=2: lines.append(probe.textbbox((w*.5,h*.58),"现场实拍",font=font,anchor="mm",stroke_width=1))
    x1, x2 = min(t[0] for t in lines)-4, max(t[2] for t in lines)+4
    y1, y2 = min(t[1] for t in lines)-4, max(t[3] for t in lines)+4
    print(x1/w,y1/h,(x2-x1)/w,(y2-y1)/h)
    sys.exit(0)
if len(sys.argv) == 3:
    base = b""
    if base_video:
        # Exclude the source movie's pre-existing lower-third title; use its real
        # skin, fabric and room textures as known ground truth for the new glyphs.
        base = subprocess.check_output(["ffmpeg","-hide_banner","-loglevel","error","-ss",str(9+index*12),
            "-i",base_video,"-frames:v","12","-vf",f"fps=10,crop=iw:ih*0.67:0:0,scale={w}:{h}:force_original_aspect_ratio=increase,crop={w}:{h}",
            "-f","rawvideo","-pix_fmt","rgb24","-"])
        assert len(base) == 12*w*h*3

    movie = subprocess.Popen(["ffmpeg","-hide_banner","-loglevel","error","-y","-f","rawvideo","-pix_fmt","rgb24","-s",f"{w}x{h}","-r","10","-i","-","-f","lavfi","-i","sine=duration=1.2","-c:a","aac","-c:v","h264_videotoolbox","-b:v","1500k","-pix_fmt","yuv420p","-shortest", str(folder/"input.mp4")],stdin=subprocess.PIPE)
    for n in range(12):
        shot = n >= 6 and index % 3 == 0
        im = Image.new("RGB",(w,h))
        bg = ImageDraw.Draw(im)
        for y in range(h):
            c = 40 + y * 52 // h + (32 if shot else 0)
            bg.line([(0,y),(w,y)], fill=(c+6,c+20,c+9))
        if index % 3 != 1:
            x = round((w+70)*n/12)-60
            bg.ellipse((x,h*.5,x+60,h*.83),fill=(165,88,60))
        if base:
            stride = w*h*3
            im = Image.frombytes("RGB",(w,h),base[n*stride:(n+1)*stride])
            bg = ImageDraw.Draw(im)
        im.save(folder/f"clean-{n}.png")
        if 2 <= n < 10:
            bg.text((w*.5,h*.72),"菜单 68 元",font=font,fill="white",stroke_width=1,stroke_fill="#151515",anchor="mm")
            if index % 4 >= 2:
                bg.text((w*.5,h*.58),"现场实拍",font=font,fill="white",stroke_width=1,stroke_fill="#151515",anchor="mm")
        movie.stdin.write(im.tobytes())
    movie.stdin.close()
    assert movie.wait() == 0
else:
    def pixels(path):
        return subprocess.check_output(["ffmpeg","-hide_banner","-loglevel","error","-i",str(path),"-map","0:v:0","-f","rawvideo","-pix_fmt","rgb24","-"])
    src, result = [pixels(folder/name) for name in ("input.mp4", os.getenv("SUBTITLE_TEST_RENDER","output.mov"))]
    stride = w*h*3
    assert len(src) == len(result) == 12*stride, (len(src),len(result))
    scores, untouched, collateral, pieces = [], [], [], []
    for n in range(12):
        begin = n*stride
        clean = Image.open(folder/f"clean-{n}.png")
        orig, new = (Image.frombytes("RGB",(w,h),data[begin:begin+stride]) for data in (src,result))
        if not 2 <= n < 10:
            untouched.append(sum(ImageStat.Stat(ImageChops.difference(orig,new)).mean)/3)
            continue
        # Score glyph pixels against the clean reference independently of the repair mask.
        mask = ImageChops.difference(orig,clean).convert("L").point(lambda p: 255 if p > 28 else 0)
        glyphs = Image.new("L",(w,h))
        paint = ImageDraw.Draw(glyphs)
        paint.text((w*.5,h*.72),"菜单 68 元",font=font,fill=255,stroke_width=2,stroke_fill=255,anchor="mm")
        if index % 4 >= 2:
            paint.text((w*.5,h*.58),"现场实拍",font=font,fill=255,stroke_width=2,stroke_fill=255,anchor="mm")
        mask = ImageChops.multiply(mask,glyphs)
        non_glyphs = ImageChops.invert(glyphs).crop(rect)
        collateral.append(sum(ImageStat.Stat(ImageChops.difference(orig,new).crop(rect),non_glyphs).mean)/3)
        def error(im):
            return sum(ImageStat.Stat(ImageChops.difference(im,clean),mask).mean)/3
        scores.append(error(new)/error(orig))
        for cy in ([h*.58,h*.72] if index%4>=2 else [h*.72]):
            for column in range(-2,3):
                cx = w*.5+column*14
                cell = (int(cx-7),int(cy-10),int(cx+7),int(cy+10))
                key = mask.crop(cell)
                if sum(key.tobytes())<18*255: continue
                before = sum(ImageStat.Stat(ImageChops.difference(orig,clean).crop(cell),key).mean)
                after = sum(ImageStat.Stat(ImageChops.difference(new,clean).crop(cell),key).mean)
                pieces.append(after/max(1,before))
    print(f"fixture={index} residual_error_ratio={max(scores):.3f} untouched_MAE={max(untouched):.3f} selected_non_glyph_MAE={max(collateral):.3f} worst_glyph_cell_ratio={max(pieces):.3f}", flush=True)
    if os.getenv("SUBTITLE_DIAGNOSTIC") == "1": sys.exit(0)
    assert max(scores)<.42 and max(untouched)<5 and max(collateral)<7 and max(pieces)<.57
