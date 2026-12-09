"""Merges the bucketed Core ML packages of each stage into one multifunction package per stage.

A multifunction package stores identical weights once and exposes one fixed-shape function per
bucket. The function names are the contract with SynthesisPipeline.swift: t{tokens} for the duration
stage, t{frames} for the pitch stage, bucket_{seconds}s for the decoder front.

usage: merge_multifunction.py --exported DIRECTORY --pinned DIRECTORY --output DIRECTORY
  exported  the output directories of the export scripts, side by side (duration, pitch, decoder)
  pinned    the pinned Hugging Face packages (coreml-dpre-ane/kokoro_decoder_pre_{3,7}s.mlpackage)
  output    receives the five multifunction packages
"""
import argparse
from pathlib import Path

import coremltools as ct

TOKEN_CAPACITIES = (32, 64, 128)
PITCH_FRAMES = (80, 120, 280)


def merge(functions: dict[str, Path], destination: Path) -> None:
    descriptor = ct.utils.MultiFunctionDescriptor()
    for function, package in functions.items():
        descriptor.add_function(str(package.resolve()), src_function_name="main", target_function_name=function)
    descriptor.default_function_name = next(iter(functions))
    ct.utils.save_multifunction(descriptor, str(destination))
    print(destination.name, list(functions), flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--exported", required=True, type=Path)
    parser.add_argument("--pinned", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    arguments = parser.parse_args()
    exported, pinned, output = arguments.exported, arguments.pinned, arguments.output
    output.mkdir(parents=True, exist_ok=True)

    merge({f"t{t}": exported / "duration" / f"kokoro_duration_front_fp32_t{t}.mlpackage" for t in TOKEN_CAPACITIES},
          output / "kokoro_duration_front_multifunction.mlpackage")
    merge({f"t{t}": exported / "duration" / f"kokoro_duration_back_t{t}.mlpackage" for t in TOKEN_CAPACITIES},
          output / "kokoro_duration_back_multifunction.mlpackage")
    merge({f"t{t}": exported / "pitch" / f"kokoro_f0ntrain_front_t{t}_fp32.mlpackage" for t in PITCH_FRAMES},
          output / "kokoro_pitch_front_multifunction.mlpackage")
    merge({f"t{t}": exported / "pitch" / f"kokoro_f0ntrain_back_fp32_t{t}.mlpackage" for t in PITCH_FRAMES},
          output / "kokoro_pitch_back_multifunction.mlpackage")
    merge({
        "bucket_2s": exported / "decoder" / "kokoro_decoder_pre_ane_2s.mlpackage",
        "bucket_3s": pinned / "coreml-dpre-ane" / "kokoro_decoder_pre_3s.mlpackage",
        "bucket_7s": pinned / "coreml-dpre-ane" / "kokoro_decoder_pre_7s.mlpackage",
    }, output / "kokoro_decoder_pre_multifunction.mlpackage")


if __name__ == "__main__":
    main()
