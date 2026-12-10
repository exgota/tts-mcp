#!/bin/bash
# Stops the launchd agent, removes the Claude Code and Codex hooks, the binary, models and caches.
# The pronunciation lexicon and notification settings in ~/.config/tts-mcp are kept.
set -euo pipefail

label="local.tts_mcp.daemon"
project_directory="$(cd "$(dirname "$0")/.." && pwd)"
# Hooks that call a removed binary would report an error on every turn. A settings file the
# script cannot read is reported and left alone; the rest of the uninstall still runs.
if [[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" ]]; then
    /usr/bin/python3 -I "$project_directory/Scripts/install_hooks.py" --agent claude --uninstall \
        || echo "remove the tts-mcp entries from ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json by hand" >&2
fi
if [[ -f "${CODEX_HOME:-$HOME/.codex}/hooks.json" ]]; then
    /usr/bin/python3 -I "$project_directory/Scripts/install_hooks.py" --agent codex --uninstall \
        || echo "remove the tts-mcp entries from ${CODEX_HOME:-$HOME/.codex}/hooks.json by hand" >&2
fi
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$label.plist" "$HOME/.local/bin/tts-mcp"
rm -rf "$HOME/.local/share/tts-mcp" "$HOME/Library/Caches/tts-mcp" "$(getconf DARWIN_USER_TEMP_DIR)tts-mcp-turns"
echo "Removed the tts-mcp binary, models, hooks and launchd agent (kept ~/.config/tts-mcp)."
echo "Also remove the tts-mcp entry from your MCP client configs."
