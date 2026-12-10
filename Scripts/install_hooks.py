#!/usr/bin/env python3
"""Adds the tts-mcp lifecycle hooks to an agent's settings, or removes them.

  --agent claude   Claude Code: ~/.claude/settings.json (the default)
  --agent codex    Codex: $CODEX_HOME/hooks.json, else ~/.codex/hooks.json. Codex runs a new or
                   changed hook only after you approve it: open Codex and type /hooks.

Every other setting and hook stays as it is: entries whose command is a program named tts-mcp
(or the --binary given) with `hook` as its first argument are replaced and nothing else is
touched. A file that already holds exactly these entries is left as it is, so the order of the
hooks in it, which Codex's approval depends on, does not change. Key order is kept; the file is
written with two-space indentation. The previous file is saved beside it as <name>.bak.<time> before any change,
and a symbolic link is written through, not replaced. These files apply to every session of
that agent on this Mac, including the ones T3 Code starts.

usage: install_hooks.py [--agent claude|codex] [--settings PATH] [--binary PATH] [--uninstall] [--dry-run]
"""
import argparse
import json
import os
import shlex
import sys
import tempfile
import time
from pathlib import Path

# (event, matcher) for each agent. UserPromptSubmit records when the turn began and PostToolUse on
# speak records that the agent spoke, or the line it left for the end of the turn; the rest are
# announced (see README, "What you hear"). Every hook runs in the foreground and returns in about
# 30 ms: Claude Code kills background (async) hooks when it exits, which would lose the last
# announcement of a session, and a foreground record is written before the Stop that reads it.
# Codex has the same four events with the same fields, and no StopFailure or Notification. It
# names an MCP tool with "_" for every character that is not a letter or a digit, so the speak
# tool of the server tts-mcp is mcp__tts_mcp__speak there; the matcher accepts both.
SPEAK_TOOL = "mcp__tts[-_]mcp__speak"
EVENTS = {
    "claude": [
        ("UserPromptSubmit", None),
        ("Stop", None),
        ("StopFailure", None),
        ("PermissionRequest", None),
        ("Notification", "permission_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input"),
        ("PostToolUse", SPEAK_TOOL),
    ],
    "codex": [
        ("UserPromptSubmit", None),
        ("Stop", None),
        ("PermissionRequest", None),
        ("PostToolUse", SPEAK_TOOL),
    ],
}


def default_settings(agent: str) -> Path:
    if agent == "codex":
        return Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "hooks.json"
    return Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude") / "settings.json"


class Unexpected(Exception):
    pass
def command_for(binary: str) -> str:
    return f'"{binary}" hook'


def is_ours(handler: dict, binary: str) -> bool:
    """A command whose program is named tts-mcp, or is the binary given, and whose first argument is hook."""
    try:
        words = shlex.split(str(handler.get("command", "")))
    except ValueError:
        return False
    return len(words) >= 2 and words[1] == "hook" and (os.path.basename(words[0]) == "tts-mcp" or words[0] == binary)


def ours_in(settings: dict, binary: str) -> list:
    """Our entries as sorted (event, matcher, command), to compare with the ones wanted."""
    found = []
    hooks = settings.get("hooks")
    for event, groups in (hooks.items() if isinstance(hooks, dict) else []):
        for group in (groups if isinstance(groups, list) else []):
            handlers = group.get("hooks") if isinstance(group, dict) else None
            for handler in (handlers if isinstance(handlers, list) else []):
                if isinstance(handler, dict) and is_ours(handler, binary):
                    found.append((event, group.get("matcher") or "", handler.get("command")))
    return sorted(found)


def without_ours(settings: dict, binary: str) -> dict:
    hooks = settings.get("hooks")
    if not isinstance(hooks, dict):
        return settings
    for event in list(hooks):
        groups = hooks[event]
        if not isinstance(groups, list):
            continue
        kept = []
        for group in groups:
            handlers = group.get("hooks") if isinstance(group, dict) else None
            if not isinstance(handlers, list):
                kept.append(group)
                continue
            remaining = [handler for handler in handlers if not (isinstance(handler, dict) and is_ours(handler, binary))]
            if remaining:
                kept.append(dict(group, hooks=remaining) if len(remaining) != len(handlers) else group)
        if kept:
            hooks[event] = kept
        else:
            del hooks[event]
    if not hooks:
        del settings["hooks"]
    return settings


def with_ours(settings: dict, binary: str, agent: str) -> dict:
    hooks = settings.setdefault("hooks", {})
    if not isinstance(hooks, dict):
        raise Unexpected("hooks is not a JSON object")
    for event, matcher in EVENTS[agent]:
        group = {"hooks": [{"type": "command", "command": command_for(binary), "timeout": 10}]}
        if matcher:
            group = {"matcher": matcher, **group}
        groups = hooks.setdefault(event, [])
        if not isinstance(groups, list):
            raise Unexpected(f"hooks.{event} is not a list")
        groups.append(group)
    return settings


def save_backup(path: Path, mode: int) -> Path:
    """Copies the file byte for byte to a new settings.json.bak.<time> with the same permissions
    (the file can hold secrets in `env`). Never overwrites an earlier backup."""
    stamp = time.strftime("%Y%m%d-%H%M%S")
    contents = path.read_bytes()
    for attempt in range(1000):
        backup = path.with_name(f"{path.name}.bak.{stamp}" + (f".{attempt}" if attempt else ""))
        try:
            descriptor = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        except FileExistsError:
            continue
        try:
            os.fchmod(descriptor, mode)
            os.write(descriptor, contents)
        finally:
            os.close(descriptor)
        return backup
    raise OSError(f"no free backup name beside {path}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--agent", choices=sorted(EVENTS), default="claude")
    parser.add_argument("--settings", type=Path, help="the file to edit, when it is not the agent's usual one")
    parser.add_argument("--binary", default="$HOME/.local/bin/tts-mcp",
                        help="the tts-mcp the hooks run; $HOME is expanded by the hook shell")
    parser.add_argument("--uninstall", action="store_true")
    parser.add_argument("--dry-run", action="store_true", help="print the new settings instead of writing them")
    arguments = parser.parse_args()

    path = (arguments.settings or default_settings(arguments.agent)).expanduser().resolve()
    original = path.read_text() if path.exists() else "{}\n"
    try:
        settings = json.loads(original)
    except ValueError as error:
        print(f"{path} is not valid JSON ({error}); nothing changed", file=sys.stderr)
        return 1
    if not isinstance(settings, dict):
        print(f"{path} does not hold a JSON object; nothing changed", file=sys.stderr)
        return 1

    # An entry from an earlier README that speaks a fixed sentence would now be heard with ours.
    others = []
    for groups in (settings.get("hooks") or {}).values() if isinstance(settings.get("hooks"), dict) else []:
        for group in groups if isinstance(groups, list) else []:
            for handler in (group.get("hooks") or []) if isinstance(group, dict) else []:
                command = str(handler.get("command", "")) if isinstance(handler, dict) else ""
                if not arguments.uninstall and "tts-mcp" in command and " say " in command + " ":
                    others.append(command)
    for command in others:
        print(f"note: {path} also runs `{command}`; remove that entry, or the event is spoken twice", file=sys.stderr)

    wanted = sorted((event, matcher or "", command_for(arguments.binary)) for event, matcher in EVENTS[arguments.agent])
    if not arguments.uninstall and ours_in(settings, arguments.binary) == wanted:
        if arguments.dry_run:
            print(original, end="")
        else:
            print(f"{path}: already up to date")
        return 0
    try:
        updated = without_ours(json.loads(original), arguments.binary)
        if not arguments.uninstall:
            updated = with_ours(updated, arguments.binary, arguments.agent)
    except Unexpected as error:
        print(f"{path}: {error}; nothing changed", file=sys.stderr)
        return 1
    text = json.dumps(updated, indent=2, ensure_ascii=False) + "\n"
    if arguments.dry_run:
        print(text, end="")
        return 0
    if updated == settings:
        print(f"{path}: already up to date")
        return 0

    mode = path.stat().st_mode & 0o777 if path.exists() else 0o644
    if path.exists():
        print(f"saved the previous settings as {save_backup(path, mode)}")
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False, prefix=".settings.") as handle:
        handle.write(text)
    os.chmod(handle.name, mode)
    os.replace(handle.name, path)
    print(f"{path}: tts-mcp hooks {'removed' if arguments.uninstall else 'installed'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
