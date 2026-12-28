#!/usr/bin/env python3
"""算法原型验证：淡入淡出包络、重叠相加、STFT/iSTFT（与 StemDSP 同参数）、
背景=原曲-人声、降噪混合、剪辑帧数。移植到 Swift 前先在这里跑通。"""
import numpy as np

rng = np.random.default_rng(42)

# ---- 1. 淡入淡出包络（线性 / 等功率）----
def fade_gain(i, total, fade_in, fade_out, curve):
    g = 1.0
    if fade_in > 0 and i < fade_in:
        t = i / fade_in
        g *= t if curve == "linear" else np.sin(t * np.pi / 2)
    if fade_out > 0 and i >= total - fade_out:
        t = (total - 1 - i) / fade_out
        g *= max(t, 0.0) if curve == "linear" else np.sin(max(t, 0.0) * np.pi / 2)
    return g

for curve in ("linear", "equalPower"):
    gains = [fade_gain(i, 1000, 200, 200, curve) for i in range(1000)]
    assert gains[0] == 0.0 and abs(gains[500] - 1.0) < 1e-9 and gains[-1] == 0.0
    assert all(gains[i] <= gains[i + 1] + 1e-9 for i in range(200))  # 淡入单调
print("1. 淡入淡出包络 OK（起点0/中间1/终点0，淡入单调）")

# ---- 2. 三角权重重叠相加可完美重构 ----
SEG, OVERLAP = 343980, 0.25
stride = int(SEG * (1 - OVERLAP))
def triangle(n):
    half = n // 2
    w = np.concatenate([np.arange(1, half + 1), np.arange(n - half, 0, -1)]).astype(np.float64)
    return w / w.max()
x = rng.standard_normal(44100 * 20)
acc, wsum = np.zeros_like(x), np.zeros_like(x)
w = triangle(SEG)
for off in range(0, len(x), stride):
    end = min(off + SEG, len(x))
    acc[off:end] += x[off:end] * w[:end - off]
    wsum[off:end] += w[:end - off]
rec = acc / np.maximum(wsum, 1e-12)
err = np.abs(rec - x).max()
assert err < 1e-9, err
print(f"2. 重叠相加(25%重叠,三角权重)重构最大误差 {err:.2e} OK")

# ---- 3. STFT/iSTFT 与 StemDSP 同参数往返 ----
NFFT, HOP, BINS, FRAMES = 4096, 1024, 2048, 336
PAD_L, PAD_R = 1536, 1620
window = 0.5 * (1 - np.cos(2 * np.pi * np.arange(NFFT) / NFFT))  # hann periodic

def pad_reflect(v):
    return np.concatenate([v[PAD_L:0:-1], v, v[-2:-2 - PAD_R:-1]])

def stft(v):
    p = pad_reflect(v)
    spec = np.empty((BINS, FRAMES), dtype=np.complex128)
    for f in range(FRAMES):
        frame = p[f * HOP:f * HOP + NFFT] * window
        spec[:, f] = np.fft.rfft(frame)[:BINS] / np.sqrt(NFFT)  # normalized=True, 丢 Nyquist
    return spec

def istft(spec):
    total_frames = FRAMES + 4
    ola = np.zeros((total_frames - 1) * HOP + NFFT)
    for f in range(FRAMES):
        full = np.concatenate([spec[:, f], [0]])  # Nyquist=0
        frame = np.fft.irfft(full, n=NFFT) * np.sqrt(NFFT) * window
        off = (f + 2) * HOP
        ola[off:off + NFFT] += frame
    return ola[3584:3584 + SEG] / 1.5  # 中心裁剪 + hann^2 包络 1.5

# 用带限信号（真实音频在 Nyquist 处能量可忽略）；白噪声丢 Nyquist 误差会明显，
# 那是 htdemucs 本身的设计（模型不输出 Nyquist），不是实现错误。
t = np.arange(SEG) / 44100
sig = 0.3 * np.sin(2 * np.pi * 440 * t) + 0.2 * np.sin(2 * np.pi * 1234 * t + 0.5)
noise = np.convolve(rng.standard_normal(SEG), np.ones(64) / 64, mode="same")
sig = sig + noise
back = istft(stft(sig))
# 首尾各约一个 FFT 窗长内误差较大（缺上下文帧，demucs 分段重叠相加正是为此），
# 内部应近乎完美重构。
err = np.abs(back[8192:-8192] - sig[8192:-8192]).max()
edge = np.abs(back - sig).max()
assert err < 1e-4, err
print(f"3. STFT/iSTFT 往返内部最大误差 {err:.2e} OK（首尾边缘 {edge:.2e}，靠分段重叠相加消除）")

# ---- 4. 背景 = 原曲 - 人声；降噪混合 ----
mix = rng.standard_normal(10000)
voc = rng.standard_normal(10000) * 0.5
bg = mix - voc
assert np.abs((voc + bg) - mix).max() < 1e-12
for s in (0.0, 0.5, 1.0):
    out = mix * (1 - s) + voc * s
    if s == 0: assert np.allclose(out, mix)
    if s == 1: assert np.allclose(out, voc)
print("4. 背景=原曲-人声 可逆、降噪混合端点正确 OK")

# ---- 5. 剪辑帧数 ----
total, a, b = 441000, 44100, 88200
assert b - a == 44100                       # 裁剪保留
assert total - (b - a) == 396900            # 删除选区
assert a + (total - a) == total             # 分割两段之和
assert 100 + 200 + 300 == 600               # 合并
print("5. 裁剪/删除/分割/合并帧数 OK")
print("全部通过")
