"""Signal-to-noise ratio of native vocoder output against the FP32 PyTorch Kokoro-82M.

    TTSBenchmark capture Benchmark/Prompts/technical_alerts.json <captures> 12
    python compare_with_reference.py <captures> <directory with config.json and kokoro-v1_0.pth>

Needs torch, transformers, numpy, loguru, huggingface_hub and `kokoro` (installed with
--no-deps) in a throwaway environment, and the weights from hexgrad/Kokoro-82M.

Both sides get the same tokens, voice row, speed, token durations and noise. Two numbers:
  same excitation   the reference is also given the native harmonic source, so this isolates
                    the neural network's numerics (FP16 on the Neural Engine against FP32)
  end to end        the reference builds its own harmonic source from its own pitch curve
"""
import glob
import json
import math
import os
import sys
import types

import numpy

# kokoro/__init__ imports its text frontend; only the model is needed here.
misaki = types.ModuleType("misaki")
for name in ("en", "espeak"):
    module = types.ModuleType("misaki." + name)
    module.MToken = object
    setattr(misaki, name, module)
    sys.modules["misaki." + name] = module
sys.modules["misaki"] = misaki

import torch  # noqa: E402
from kokoro.model import KModel  # noqa: E402

captures, weights = sys.argv[1], sys.argv[2]
model = KModel(
    repo_id="hexgrad/Kokoro-82M",
    config=os.path.join(weights, "config.json"),
    model=os.path.join(weights, "kokoro-v1_0.pth"),
).eval()
original_randn_like = torch.randn_like


def read(path):
    return torch.from_numpy(numpy.fromfile(path, dtype=numpy.float32).copy())


def ratio(reference, test):
    length = min(len(reference), len(test))
    reference, test = reference[:length].double(), test[:length].double()
    return 10 * math.log10(float((reference ** 2).sum() / ((reference - test) ** 2).sum()))


def energies(reference, test):
    length = min(len(reference), len(test))
    reference, test = reference[:length].double(), test[:length].double()
    return float((reference ** 2).sum()), float(((reference - test) ** 2).sum())


def spectral_distance(reference, test):
    """Mean absolute log-magnitude difference in dB over frames that carry sound."""
    window = torch.hann_window(1024)

    def spectrum(signal):
        return 20 * torch.log10(
            torch.stft(signal.float(), 1024, 256, window=window, return_complex=True).abs() + 1e-4)

    length = min(len(reference), len(test))
    a, b = spectrum(reference[:length]), spectrum(test[:length])
    audible = a.max(dim=0).values > 0
    return float((a[:, audible] - b[:, audible]).abs().mean())


@torch.no_grad()
def reference_audio(header, noise, harmonic):
    tokens = torch.tensor([header["tokens"]], dtype=torch.long)
    style = torch.tensor([header["style"]], dtype=torch.float32)
    count = tokens.shape[1]
    lengths = torch.tensor([count])
    mask = torch.zeros((1, count), dtype=torch.bool)
    encoded = model.bert_encoder(model.bert(tokens, attention_mask=(~mask).int())).transpose(-1, -2)
    prosody = style[:, 128:]
    hidden = model.predictor.text_encoder(encoded, prosody, lengths, mask)
    recurrent, _ = model.predictor.lstm(hidden)
    predicted = torch.sigmoid(model.predictor.duration_proj(recurrent)).sum(axis=-1) / header["speed"]
    predicted = torch.round(predicted).clamp(min=1).long().squeeze(0)
    mismatched = int((predicted != torch.tensor(header["modelDurations"])).sum())

    durations = torch.tensor(header["durations"])
    indices = torch.repeat_interleave(torch.arange(count), durations)
    alignment = torch.zeros((count, len(indices)))
    alignment[indices, torch.arange(len(indices))] = 1
    alignment = alignment.unsqueeze(0)
    pitch, energy = model.predictor.F0Ntrain(hidden.transpose(-1, -2) @ alignment, prosody)
    text = model.text_encoder(tokens, lengths, mask) @ alignment

    def seeded(value):
        if value.dim() == 3 and value.shape[-1] == 9:
            return noise
        return original_randn_like(value)

    torch.randn_like = seeded
    generator = model.decoder.generator
    transform = generator.stft.transform
    try:
        own = model.decoder(text, pitch, energy, style[:, :128]).squeeze()
        generator.stft.transform = lambda signal: (harmonic[:, :11], harmonic[:, 11:])
        shared = model.decoder(text, pitch, energy, style[:, :128]).squeeze()
    finally:
        generator.stft.transform = transform
        torch.randn_like = original_randn_like
    return own, shared, mismatched


results = []
pooled_signal = pooled_noise = 0.0
for path in sorted(glob.glob(os.path.join(captures, "*.json"))):
    base = path[: -len(".json")]
    header = json.load(open(path))
    samples = header["frames"] * 600
    noise = read(base + ".noise.f32").reshape(9, samples).T.unsqueeze(0)
    harmonic = read(base + ".harmonic.f32").reshape(1, 22, header["frames"] * 120 + 1)
    native = read(base + ".audio.f32")
    own, shared, mismatched = reference_audio(header, noise, harmonic)
    row = (ratio(shared, native), ratio(own, native), spectral_distance(own, native), mismatched,
           len(header["tokens"]))
    results.append(row)
    signal, error = energies(shared, native)
    pooled_signal += signal
    pooled_noise += error
    print(f"{os.path.basename(base)}: same excitation {row[0]:5.1f} dB, end to end {row[1]:5.1f} dB, "
          f"spectral distance {row[2]:.2f} dB, duration mismatches {row[3]}/{row[4]}")

for label, column in (("same excitation SNR", 0), ("end to end SNR", 1), ("spectral distance", 2)):
    values = sorted(row[column] for row in results)
    print(f"{label}: min {values[0]:.2f}, median {values[len(values) // 2]:.2f}, max {values[-1]:.2f} dB")
passing = sum(row[0] >= 40 for row in results)
print(f"same excitation SNR pooled over the set: {10 * math.log10(pooled_signal / pooled_noise):.2f} dB; "
      f"{passing} of {len(results)} utterances at or above 40 dB")
