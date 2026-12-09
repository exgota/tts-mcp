#!/bin/bash
# One-line install of tts-mcp from source:
#
#   curl -fsSL https://raw.githubusercontent.com/exgota/tts-mcp/main/Scripts/install_from_source.sh | bash -s -- --hooks
#
# Clones (or updates) the repository, compiles it locally with Swift and runs
# Scripts/install_service.sh with the same arguments (--hooks also adds the Claude Code hooks).
# The binary is built on this Mac and ad-hoc signed by the linker, so no Apple Developer
# certificate and no notarization are involved.
#
# Environment:
#   TTS_MCP_REPOSITORY        git URL to clone (default: the GitHub repository above)
#   TTS_MCP_REFERENCE         branch or tag to build (default: main)
#   TTS_MCP_SOURCE_DIRECTORY  where the source lives (default: ~/.local/src/tts-mcp)
set -euo pipefail

repository="${TTS_MCP_REPOSITORY:-https://github.com/exgota/tts-mcp.git}"
reference="${TTS_MCP_REFERENCE:-main}"
source_directory="${TTS_MCP_SOURCE_DIRECTORY:-$HOME/.local/src/tts-mcp}"

fail() { echo "tts-mcp: $*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || fail "macOS is required."
[[ "$(uname -m)" == "arm64" ]] || fail "Apple Silicon (arm64) is required."
major="$(sw_vers -productVersion | cut -d . -f 1)"
[[ "$major" -ge 15 ]] || fail "macOS 15 or later is required (found $(sw_vers -productVersion))."
command -v git > /dev/null || fail "git is required. Install Xcode from the App Store."
command -v swift > /dev/null || fail "Swift is required. Install Xcode from the App Store."
# The Command Line Tools lack the FoundationModels macro plugin the build needs.
xcrun --find xcodebuild > /dev/null 2>&1 \
    || fail "Xcode is required, not just the Command Line Tools. Install Xcode and run: sudo xcode-select --switch /Applications/Xcode.app"

if [[ -d "$source_directory/.git" ]]; then
    echo "Updating tts-mcp source in $source_directory..."
    git -C "$source_directory" fetch --quiet --tags origin
else
    echo "Cloning tts-mcp into $source_directory..."
    mkdir -p "$(dirname "$source_directory")"
    git clone --quiet "$repository" "$source_directory"
fi
git -C "$source_directory" checkout --quiet "$reference"
if git -C "$source_directory" symbolic-ref --quiet HEAD > /dev/null; then
    git -C "$source_directory" pull --quiet --ff-only origin "$reference"
fi

exec "$source_directory/Scripts/install_service.sh" "$@"
