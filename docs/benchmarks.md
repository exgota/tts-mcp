# Benchmarks and verification

## Scorecard

Measured on a base M4 Mac mini (16 GB, macOS 27.0.1) with the v1.3 release build and the v1.2
model pack. Service numbers come from a daemon under `launchd` (process type Interactive) at
volume zero, isolated from the installed one.

| Metric | Result |
| --- | --- |
| `speak` MCP tool return | **0.2 ms** median, 0.6 ms p95 (20 calls; the call never waits for audio) |
| Time to first sound, warm | **41 ms** median, 45 ms p95 (the chime starts while the words are synthesized) |
| Time to first sound after a quiet spell | **about 110 ms** after 60 or 120 s idle (106 to 113 ms in three of four runs, 46 ms in one) |
| Synthesis of a typical 3 s alert | **about 92 ms** in the engine (duration 33, pitch 7, decoder 2, vocoder 45); 106 ms median, 113 ms p95 inside the service |
| Memory | **90 MB** resident at rest (75 s after the last alert), **156 MB** peak; the very first start peaks at 203 MB while Core ML compiles for the chip |
| Disk | 355 MB of models and about 270 MB of Core ML compile cache, zero Python |
| Audio fidelity | **42.5 dB** signal-to-noise against the FP32 Kokoro model, pooled over 65 clips (worst clip 37.2 dB); 0 non-finite samples, 0 clipped |
| Developer jargon | **0.99%** word error rate on 30 technical alerts (1.66% without the homophone table), **0.78%** on 12 held-out alerts |
| Concurrency | **10 simultaneous calls**, twice: 10/10 spoken, 0 dropped, 0 overlapping, returns 2.8 and 2.0 ms p95 |
| Hook cost | Decision **5.7 µs**; the whole `tts-mcp hook` process 16 ms median for a prompt, 6 ms for a turn end that chimes |
| A new prompt stops playback | Silence **78 ms** after the prompt's hook starts, 30 ms fade included |
| Durability (v1.0 run) | Recovered from `kill -9` in 1.2 to 1.7 s; 326/326 alerts delivered in a 15-minute soak |

Word error rate is measured round trip: synthesize with `tts-mcp`, transcribe with Parakeet Ultra,
and compare against the ground truth on pull request numbers, versions, `kebab-case` repository
names, model names and units. The durability checks were not rerun for v1.3; its queue keeps the
same one-speaker design.

## Exit gates

The harness checks these targets. Its subcommands and source comments refer to them as G1 to G7.

| Gate | Target | v1.3 |
| --- | --- | --- |
| G1 Speed | Warm p95 synthesis under 150 ms for a typical 3 s alert; MCP tool call returns in under 20 ms | Met |
| G2 Footprint | Resident memory under 500 MB idle and 900 MB peak; total disk under 500 MB | Memory met; disk missed (about 625 MB, most of it the Core ML compile cache of the FP32 stages) |
| G3 Audio | No non-finite samples or clipping; at least 40 dB against the FP32 Kokoro model; round-trip word error rate under 2.5% on the 30-prompt technical suite | Met |
| G4 Concurrency | 10 simultaneous calls: no overlapping audio, no dropped alerts, every call returns in under 20 ms | Met |
| G5 Durability | `launchd` service recovers from `kill -9` in under 3 s, survives output device changes and a soak test | Met in v1.0, not rerun |
| G6 Disk hygiene | No leftover caches, `.mlpackage` intermediates or temporary environments | Met (the pack ships compiled) |
| G7 Live client | Registered in an MCP client and verified with a live `speak` call | Met in v1.0 |

Disk is the one missed gate. Core ML's compile cache keeps a full copy of the FP32 weights per
function, and the FP32 duration and pitch stages are what lifted signal-to-noise from 40.4 to
42.5 dB; see [architecture.md](architecture.md).

## Inference engine comparison

| Engine | Speed | Load and memory | Source |
| --- | --- | --- | --- |
| **Core ML staged** (`kokoro-coreml` packages, CPU FP32 + Neural Engine FP16, used here) | **about 92 ms** for a 3 s alert (base M4) | **under 1 s** load; 90 MB at rest, 156 MB peak | Measured in `tts-mcp` |
| **Core ML staged**, upstream benchmarks | 95 ms median (3 s, M1 Mac mini), 74 ms median (3 s, M2 Ultra) | | Published by [kokoro-coreml](https://github.com/mattmireles/kokoro-coreml) |
| **Core ML 7-stage** ([FluidAudio](https://github.com/FluidInference/FluidAudio)) | about 100 ms against about 72 ms for the staged packages (3 s, base M4) | about 34 s load, larger disk footprint | Measured head to head on the same M4 |
| **MLX** ([mlx-audio](https://github.com/Blaizzy/mlx-audio) 0.4.3 / [kokoro-ios](https://github.com/mlalma/kokoro-ios) 1.0.8) | 8.1 to 9.8 times slower than `kokoro-coreml` on an M1 Mac mini; 3.5 to 4.8 times slower on M2 Ultra; 8.9 to 15.1 times slower on iPhone 15 Pro Max (the pinned mlx-audio fails every 3 s input) | `kokoro-coreml` uses 47 to 77% less peak memory than MLX on Macs, 58 to 79% less on iPhone 15 Pro Max; MLX runs out of memory at 30 s on iPhone 12 Pro | Published by [kokoro-coreml](https://github.com/mattmireles/kokoro-coreml) (October 2026); MLX was not measured on this M4 |

## Rerun locally

The benchmark harness is a separate Swift package, so the shipped binary never links a speech
recognizer. It needs macOS 26 and an installed `tts-mcp` service; service checks play at volume
zero.

```sh
swift build -c release --package-path Benchmark
B=Benchmark/.build/release/TTSBenchmark

$B latency                                                # engine synthesis timing
$B calls 20 120                                           # tool return, first sound, footprint
$B render Benchmark/Prompts/technical_alerts.json out/wav # signal checks (non-finite, clipping, loudness)
$B score  Benchmark/Prompts/technical_alerts.json out/wav # round-trip word error rate via Parakeet Ultra
$B burst 10                                               # 10 concurrent agents
$B recovery && $B devices && $B soak 15                   # crash recovery, hot plug, 15-minute soak
$B residency 70                                           # memory by step, larger bucket reload
$B idle 0 2 6 15 60                                       # first alert after each quiet spell
$B churn 200                                              # larger bucket load and unload, audio unchanged
```

- `score` downloads Parakeet Ultra through FluidAudio on its first run. Set
  `TTS_BENCHMARK_ASR_MODELS` to a folder that already holds the models to skip the download.
- The in-process checks read the installed models and lexicon. `TTS_MCP_MODEL_DIRECTORY` points
  them at another model folder, and `TTS_BENCHMARK_LEXICON=Resources/lexicon.json` at the
  repository's default lexicon.
- `calls` and `burst` talk to the installed service. `TTS_BENCHMARK_BINARY` and
  `TTS_MCP_DATA_DIRECTORY` point them at another build and the daemon serving that data folder.
- To see what a text turns into: `$B phonemes "Deploy nginx to Vercel"`.
- Signal-to-noise against the FP32 model needs a throwaway Python environment; see the header of
  [`Benchmark/Reference/compare_with_reference.py`](../Benchmark/Reference/compare_with_reference.py).
- The hook and interrupt numbers come from isolated end-to-end runs against a test daemon:
  `tts-mcp hook --dry-run` shows each decision without sound.
