"""Generate controlled 18-second mixes with known, independently measurable stems."""
import pathlib, subprocess, sys, wave
import numpy as np
root, voice_file = map(pathlib.Path, sys.argv[1:])
rate = 44100
sec = 18
t = np.arange(sec * rate) / rate
rng = np.random.default_rng(7)
raw = subprocess.check_output(["ffmpeg", "-loglevel", "error", "-i", str(voice_file), "-f", "f32le", "-ar", str(rate), "-ac", "1", "-"])
voice_mono = np.resize(np.frombuffer(raw, np.float32), len(t))
voice_mono *= .43 / np.max(np.abs(voice_mono))
voice = np.column_stack([voice_mono] * 2)
backing = np.zeros_like(voice)
noise = rng.normal(0, 1, size=len(t))
for i in range(36):
    pos = int(i * .5 * rate)
    length = min(rate, len(t)-pos)
    s = np.arange(length) / rate
    note = [48, 55, 60, 64, 53, 60, 65, 69, 43, 50, 55, 59][i % 12]
    freq = 440 * 2 ** ((note - 69) / 12)
    piano = sum(.18 / k**1.4 * np.sin(2*np.pi*freq*k*s) for k in range(1, 7))
    piano *= np.minimum(1, s*65)*np.exp(-s*3)
    percussion = noise[pos:pos+length]*.026*np.exp(-s*48)
    backing[pos:pos+length, 0] += piano*(.65 if i%2 else 1)+percussion
    backing[pos:pos+length, 1] += piano*(1 if i%2 else .65)+percussion
ambient = (noise*.013 + np.sin(t*2*np.pi*97)*.017)[:, None] * np.array([1., .82])
for name, level, ambient_level in [("music",1,0), ("room",1,1), ("weak",.24,0)]:
    mix = voice+backing*level+ambient*ambient_level
    for label, data in [(name,mix),(name+"-reference",backing*level)]:
        with wave.open(str(root/(label+".wav")), "wb") as wav:
            wav.setparams((2,2,rate,len(t),"NONE","not compressed"))
            wav.writeframes((np.clip(data, -1, 1)*32767).astype("<i2").tobytes())
with wave.open(str(root/"voice-reference.wav"),"wb") as wav:
    wav.setparams((1,2,rate,len(t),"NONE","not compressed"))
    wav.writeframes((voice_mono*32767).astype("<i2").tobytes())
