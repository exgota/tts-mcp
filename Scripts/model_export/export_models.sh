#!/bin/bash
# Builds the tts-mcp v1.2 model pack from the Kokoro-82M weights and the pinned kokoro-coreml
# files: every compiled Core ML model, voice and table the engine loads, laid out exactly as
# ~/.local/share/tts-mcp/models. This is the folder published to Hugging Face and listed in
# Scripts/model_manifest.sha256; the installer only downloads it. Needs uv, git and Xcode; takes
# 10 to 20 minutes and about 2 GB of scratch space, which is removed afterwards.
#
# usage: Scripts/model_export/export_models.sh <pack directory>
#
# Exported here (see README, "Design notes"):
#   kokoro_duration_front_multifunction   FP32 on the CPU, functions t32 t64 t128
#   kokoro_duration_back_multifunction    FP16 on the CPU, same functions
#   kokoro_pitch_front_multifunction      FP32 on the CPU, functions t80 t120 t280
#   kokoro_pitch_back_multifunction       FP32 on the CPU, same functions
#   kokoro_decoder_pre_multifunction      Neural Engine, functions bucket_2s bucket_3s bucket_7s
#   kokoro_generator_fold_2s              folded vocoder for the 2 s bucket (one row, core 160, halo 8)
# Taken from the pinned revision (artifact_manifest.sha256): the 3 s and 7 s decoder fronts (merged
# into the multifunction package above), the 3 s and 7 s vocoders, the grapheme-to-phoneme models,
# the voices, the vocabulary, the harmonic source weights and the license.
set -euo pipefail

upstream_repository="https://github.com/mattmireles/kokoro-coreml"
upstream_commit="6b3bbac077831ff7d4dd68a472c05dd2653237f7"
pinned_repository="mattmireles/kokoro-coreml"
pinned_revision="034f7741bf938fd6b4b9c75c22bc72cd795f908a"
weights_url="https://huggingface.co/hexgrad/Kokoro-82M/resolve/main"
weights_sha256="496dba118d1a58f5f3db2efc88dbdc216e0483fc89fe6e47ee1f2c53f18ad1e4"
config_sha256="5abb01e2403b072bf03d04fde160443e209d7a0dad49a423be15196b9b43c17f"

here="$(cd "$(dirname "$0")" && pwd)"
pack="${1:?usage: export_models.sh <pack directory>}"
if [[ -e "$pack" && -n "$(ls -A "$pack")" ]]; then
    echo "$pack is not empty" >&2
    exit 1
fi
mkdir -p "$pack"
pack="$(cd "$pack" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "fetching exporters at $upstream_commit"
git clone --quiet --filter=blob:none --no-checkout "$upstream_repository" "$work/upstream"
git -C "$work/upstream" sparse-checkout set --no-cone '/scripts/' '/coreml_export_*.py' '/export_*.py' '/kokoro/'
git -C "$work/upstream" checkout --quiet "$upstream_commit"
git -C "$work/upstream" apply "$here/upstream.patch"

echo "fetching the Kokoro-82M weights"
mkdir -p "$work/weights"
curl --fail --silent --show-error --location --output "$work/weights/kokoro-v1_0.pth" "$weights_url/kokoro-v1_0.pth"
curl --fail --silent --show-error --location --output "$work/weights/config.json" "$weights_url/config.json"
echo "$weights_sha256  $work/weights/kokoro-v1_0.pth" | shasum --algorithm 256 --check --quiet
echo "$config_sha256  $work/weights/config.json" | shasum --algorithm 256 --check --quiet

echo "fetching the pinned files at $pinned_revision"
pinned="$work/pinned"
while read -r _ artifact; do
    mkdir -p "$pinned/$(dirname "$artifact")"
    curl --fail --silent --show-error --location --retry 3 --output "$pinned/$artifact" \
        "https://huggingface.co/$pinned_repository/resolve/$pinned_revision/$artifact"
done < "$here/artifact_manifest.sha256"
(cd "$pinned" && shasum --algorithm 256 --check --quiet "$here/artifact_manifest.sha256")

echo "preparing the Python environment"
uv venv --quiet --python 3.11 "$work/environment"
uv pip install --quiet --python "$work/environment/bin/python" \
    torch==2.5.0 coremltools==8.3.0 numpy==1.26.4 transformers==4.44.2 "misaki[en]==0.9.4" \
    loguru==0.8.0 num2words==0.5.14 huggingface-hub==0.36.2 spacy==3.8.18 pyyaml safetensors \
    attrs cattrs pyaml protobuf sympy==1.13.1 tqdm packaging
python="$work/environment/bin/python"
weights=(--weights "$work/weights/kokoro-v1_0.pth" --config "$work/weights/config.json")

cd "$work/upstream"
echo "exporting the duration stage"
"$python" scripts/export_duration_ane.py "${weights[@]}" --tokens 32,64,128 --out "$work/exported/duration"
echo "exporting the pitch stage"
"$python" scripts/export_f0ntrain_split.py "${weights[@]}" --frames 80,120,280 --front-fp32 --out "$work/exported/pitch"
echo "exporting the 2 s decoder front"
"$python" scripts/export_decoder_pre_ane.py "${weights[@]}" --buckets 2 --out "$work/exported/decoder"
echo "exporting the 2 s vocoder"
"$python" scripts/probe_generator_ane_fold.py "${weights[@]}" --voice unused \
    --input-json "$here/fold_input_2s.json" --core 160 --halo 8 --bucket-frames 160 --mode native \
    --out "$work/exported/fold2s"

echo "merging the buckets of each stage"
packages="$work/packages"
"$python" "$here/merge_multifunction.py" --exported "$work/exported" --pinned "$pinned" --output "$packages"
cp -R "$work/exported/fold2s/gen_fold.mlpackage" "$packages/kokoro_generator_fold_2s.mlpackage"
cp -R "$pinned"/coreml/kokoro_generator_fold_3s.mlpackage "$pinned"/coreml/kokoro_generator_fold_7s.mlpackage "$packages/"

echo "compiling"
for package in "$packages"/*.mlpackage; do
    xcrun coremlc compile "$package" "$pack" > /dev/null
done
cp -R "$pinned/g2p" "$pinned/voices" "$pack/"
cp "$pinned"/runtime/*.json "$pinned/LICENSE" "$pack/"
cp "$here/model_card.md" "$pack/README.md"

# The manifest the installer checks: every file but the model card.
(cd "$pack" && find . -type f ! -name README.md | sed 's|^\./||' | LC_ALL=C sort | xargs shasum --algorithm 256) \
    > "$work/manifest"
mv "$work/manifest" "$pack.sha256"
echo "done: $(wc -l < "$pack.sha256" | tr -d ' ') files, $(du -sh "$pack" | cut -f 1), manifest at $pack.sha256"
echo "compare with Scripts/model_manifest.sha256 before publishing"
