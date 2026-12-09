---
license: apache-2.0
base_model: hexgrad/Kokoro-82M
pipeline_tag: text-to-speech
language:
  - en
tags:
  - coreml
  - kokoro
  - apple-silicon
---

# Kokoro-82M Core ML model pack for tts-mcp v1.2

The compiled Core ML models, voices and tables that [tts-mcp](https://github.com/exgota/tts-mcp)
loads, laid out as its model folder (`~/.local/share/tts-mcp/models`). The tts-mcp installer
downloads these files and checks each one against the SHA-256 manifest in its own repository, so
a changed file here fails the install instead of loading.

| Models | Runs on | Precision | Fixed shapes |
| --- | --- | --- | --- |
| `kokoro_duration_front_multifunction` | CPU | FP32 | 32, 64, 128 tokens |
| `kokoro_duration_back_multifunction` | CPU | FP16 | 32, 64, 128 tokens |
| `kokoro_pitch_front_multifunction`, `kokoro_pitch_back_multifunction` | CPU | FP32 | 80, 120, 280 frames |
| `kokoro_decoder_pre_multifunction` | Neural Engine | FP16 | 2, 3 and 7 s buckets |
| `kokoro_generator_fold_{2,3,7}s` | Neural Engine | FP16 | folded vocoder per bucket |
| `g2p/` | CPU | | grapheme-to-phoneme fallback for words outside the lexicon |

Voices: `af_heart`, `af_bella`, `am_adam`, `bf_emma`. Needs macOS 15 or later on Apple Silicon.

## Provenance

- Weights: [hexgrad/Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M), Apache-2.0.
- Split-model exporters, the 3 s and 7 s vocoders and decoder fronts, the grapheme-to-phoneme
  models and the voices: [mattmireles/kokoro-coreml](https://huggingface.co/mattmireles/kokoro-coreml)
  at revision `034f7741bf938fd6b4b9c75c22bc72cd795f908a`, Apache-2.0 (`LICENSE`).
- Built by `Scripts/model_export/export_models.sh` in the tts-mcp repository, which pins every
  input by hash.

Signal-to-noise against the FP32 PyTorch model, pooled over 65 clips: 42.5 dB (worst clip 37.2 dB).
