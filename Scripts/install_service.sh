#!/bin/bash
# Builds tts-mcp, installs the v1.2 model pack and starts the launchd user agent. Safe to run again:
# models are downloaded only when Scripts/model_manifest.sha256 changes.
#
# usage: Scripts/install_service.sh [--hooks]
#   --hooks   also add the lifecycle hooks to Claude Code and Codex, whichever is installed
#             (install_hooks.py)
#
# Environment:
#   TTS_MCP_MODEL_REPOSITORY    Hugging Face repository with the model pack (default below)
#   TTS_MCP_MODEL_REVISION      its branch, tag or commit (default v1.2, the tag this manifest matches)
#   TTS_MCP_ARTIFACT_DIRECTORY  a local copy of the model pack, installed instead of downloading
# Every model file is checked against Scripts/model_manifest.sha256 wherever it comes from.
set -euo pipefail

model_repository="${TTS_MCP_MODEL_REPOSITORY:-exgota/tts-mcp-models}"
model_revision="${TTS_MCP_MODEL_REVISION:-v1.2}"
label="local.tts_mcp.daemon"

project_directory="$(cd "$(dirname "$0")/.." && pwd)"
binary_path="$HOME/.local/bin/tts-mcp"
data_directory="$HOME/.local/share/tts-mcp"
model_directory="$data_directory/models"
config_directory="$HOME/.config/tts-mcp"
cache_directory="$HOME/Library/Caches/tts-mcp"
agent_path="$HOME/Library/LaunchAgents/$label.plist"
manifest="$project_directory/Scripts/model_manifest.sha256"
domain="gui/$(id -u)"

install_hooks=false
for argument in "$@"; do
    case "$argument" in
        --hooks) install_hooks=true ;;
        *) echo "usage: $0 [--hooks]" >&2; exit 2 ;;
    esac
done

staging_directory=""
trap '[[ -z "$staging_directory" ]] || rm -rf "$staging_directory"' EXIT

echo "[1/4] Building tts-mcp (release)..."
swift build --package-path "$project_directory" --configuration release --product tts-mcp

mkdir -p "$data_directory" "$config_directory" "$(dirname "$binary_path")" "$(dirname "$agent_path")"
chmod 700 "$data_directory"

# The pack is identified by its content, so the stamp is the manifest's own hash.
stamp="$(shasum --algorithm 256 "$manifest" | cut -d " " -f 1)"
if [[ "$(cat "$model_directory/revision" 2>/dev/null || true)" != "$stamp" ]]; then
    echo "[2/4] Installing the Core ML model pack..."
    staging_directory="$(mktemp -d "$data_directory/staging.XXXXXX")"
    models="$staging_directory/models"
    if [[ -n "${TTS_MCP_ARTIFACT_DIRECTORY:-}" ]]; then
        echo "copying the model pack from $TTS_MCP_ARTIFACT_DIRECTORY"
        while read -r _ artifact; do
            mkdir -p "$models/$(dirname "$artifact")"
            cp "$TTS_MCP_ARTIFACT_DIRECTORY/$artifact" "$models/$artifact"
        done < "$manifest"
    else
        echo "downloading the model pack (355 MB) from huggingface.co/$model_repository at $model_revision"
        while read -r _ artifact; do
            printf 'url = "https://huggingface.co/%s/resolve/%s/%s"\noutput = "%s/%s"\n' \
                "$model_repository" "$model_revision" "$artifact" "$models" "$artifact"
        done < "$manifest" > "$staging_directory/downloads"
        if ! curl --fail --silent --show-error --location --retry 3 --create-dirs \
            --parallel --parallel-max 6 --config "$staging_directory/downloads"; then
            echo "could not download the model pack from huggingface.co/$model_repository;" \
                "set TTS_MCP_MODEL_REPOSITORY, or TTS_MCP_ARTIFACT_DIRECTORY for a local copy" >&2
            exit 1
        fi
    fi
    (cd "$models" && shasum --algorithm 256 --check --quiet "$manifest")
    echo "$stamp" > "$models/revision"
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -rf "$model_directory"
    mv "$models" "$model_directory"
else
    echo "[2/4] Core ML model pack already up to date."
fi

[[ -f "$config_directory/lexicon.json" ]] || cp "$project_directory/Resources/lexicon.json" "$config_directory/"
# `tts-mcp setup` connects an agent with this copy, since the source folder may be gone by then.
install -m 644 "$project_directory/Scripts/install_hooks.py" "$data_directory/install_hooks.py"

echo "[3/4] Installing binary and launchd user agent..."

launchctl bootout "$domain/$label" 2>/dev/null || true
install -m 755 "$project_directory/.build/release/tts-mcp" "$binary_path.new"
mv -f "$binary_path.new" "$binary_path"
# Neural Engine programs compiled for earlier models would otherwise pile up.
rm -rf "$cache_directory"

cat > "$agent_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key><array><string>$binary_path</string><string>daemon</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>1</integer>
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>StandardOutPath</key><string>/dev/null</string>
    <key>StandardErrorPath</key><string>$data_directory/launchd.log</string>
</dict>
</plist>
EOF
plutil -lint "$agent_path" > /dev/null

# bootout returns before the old job is fully gone.
for attempt in 1 2 3 4 5; do
    launchctl bootstrap "$domain" "$agent_path" 2>/dev/null && break
    [[ $attempt -lt 5 ]] || launchctl bootstrap "$domain" "$agent_path"
    sleep 1
done

echo "[4/4] Waiting for the first Core ML compile (about 15 s on a first install)..."
ready=false
for attempt in $(seq 1 120); do
    if "$binary_path" status 2>/dev/null | grep -q '"state" : "ready"'; then
        ready=true
        break
    fi
    sleep 1
done
if [[ "$ready" != true ]]; then
    echo "tts-mcp did not become ready in time. Check $data_directory/daemon.log" >&2
    exit 1
fi
echo "tts-mcp is ready."

if [[ "$install_hooks" == true ]]; then
    # Only for an agent that is installed, and a file one installer cannot edit does not stop the other.
    found=false
    if [[ -d "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" ]]; then
        found=true
        echo "Adding the Claude Code hooks..."
        /usr/bin/python3 -I "$project_directory/Scripts/install_hooks.py" --agent claude \
            || echo "The Claude Code hooks were not added; see the message above." >&2
    fi
    if [[ -d "${CODEX_HOME:-$HOME/.codex}" ]]; then
        found=true
        echo "Adding the Codex hooks..."
        /usr/bin/python3 -I "$project_directory/Scripts/install_hooks.py" --agent codex \
            && echo "Codex runs a hook only after you approve it: open Codex and type /hooks." \
            || echo "The Codex hooks were not added; see the message above." >&2
    fi
    [[ "$found" == true ]] || echo "Neither Claude Code nor Codex was found. Run $binary_path setup once one is installed."
fi
echo "Try it: $binary_path say \"The build passed.\""
echo "Choose the voice and the volume: $binary_path setup"
