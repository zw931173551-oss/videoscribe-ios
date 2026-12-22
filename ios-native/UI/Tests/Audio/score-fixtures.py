"""Measure vocal bleed and backing retention against independently known stems."""
import pathlib, subprocess, sys
import numpy as np
root = pathlib.Path(sys.argv[1])
def decode(name):
    raw = subprocess.check_output(["ffmpeg","-loglevel","error","-i",str(root/name),"-ar","44100","-ac","2","-f","f32le","-"])
    return np.frombuffer(raw,np.float32).reshape(-1,2)
def db(x): return 20*np.log10(max(abs(x),1e-10))
voice = decode("voice-reference.wav")
for test, mix, out in [("music","stereo.mp4","stereo-music.m4a"),("room","room.wav","room-music.m4a"),("weak","weak.wav","weak-music.m4a")]:
    back = decode(test+"-reference.wav")
    source = decode(mix)
    result = decode(out)
    vocal_name = out.removesuffix(".m4a") + ".vocals.m4a"
    assert (root / vocal_name).exists(), f"missing separate vocal output for {test}"
    vocals = decode(vocal_name)
    assert abs(len(result) - len(vocals)) <= 2048
    length = min(map(len,[voice,back,source,result,vocals]))
    slices = [slice(0,length),slice(7*44100,9*44100),slice(15*44100,17*44100)]
    for label, seg in zip(["full","8s seam","16s seam"], slices):
        ref = np.column_stack([voice[seg].ravel(),back[seg].ravel()]).astype(np.float64)
        before = np.linalg.lstsq(ref,source[seg].ravel(),rcond=None)[0]
        after = np.linalg.lstsq(ref,result[seg].ravel(),rcond=None)[0]
        delta_voice = db(after[0]/before[0])
        delta_back = db(after[1]/before[1])
        print(f"{test} {label} vocal gain {delta_voice:.2f} dB, backing gain {delta_back:.2f} dB; discrimination {delta_back-delta_voice:.2f} dB")
        vocal_output = np.linalg.lstsq(ref,vocals[seg].ravel(),rcond=None)[0]
        vocal_retained = db(vocal_output[0]/before[0])
        music_residue = db(vocal_output[1]/before[1])
        print(f"{test} {label} vocal output: voice {vocal_retained:.2f} dB, backing {music_residue:.2f} dB")
        if not (vocal_retained > -8 and music_residue < -6 and vocal_retained-music_residue > 6):
            raise SystemExit("vocal quality threshold failed")
        if not (delta_voice < -6 and delta_back > -8 and delta_back-delta_voice > 6):
            raise SystemExit("quality threshold failed")
source = decode("stereo.mp4")
mix = decode("stereo-original.m4a")
for section in [0,8,16]:
    seg = slice(44100*section,44100*(section+1))
    ref = source[seg].flatten()
    copy = mix[seg].flatten()
    corr = np.corrcoef(ref,copy)[0,1]
    print(f"original correlation {section}s {corr:.4f}")
    assert corr > .97
