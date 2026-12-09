#!/usr/bin/env python3
"""Adds the tts-mcp lifecycle hooks to Claude Code's settings, or removes them.

Every other setting and hook stays as it is: entries whose command runs `tts-mcp hook` are
replaced and nothing else is touched. Key order is kept; the file is written with two-space
indentation. The previous file is saved beside it as settings.json.bak.<time> before any change,
and a symbolic link is written through, not replaced. Hooks in ~/.claude/settings.json
apply to every Claude Code session on this Mac, including the ones T3 Code starts.

usage: install_hooks.py [--settings PATH] [--binary PATH] [--uninstall] [--dry-run]
"""
import argparse
import json
import os
import sys
import tempfile
import time
from pathlib import Path

# (event, matcher). UserPromptSubmit records when the turn began and PostToolUse on speak records
# that the agent spoke; the rest are announced (see README, "Hooks"). Every hook runs in the
# foreground and returns in about 30 ms: Claude Code kills background (async) hooks when it exits,
# which would lose the last announcement of a session, and a foreground record is written before
# the Stop that reads it.
EVENTS = [
    ("UserPromptSubmit", None),
    ("Stop", None),
    ("StopFailure", None),
    ("PermissionRequest", None),
    ("Notification", "permission_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input"),
    ("PostToolUse", "mcp__tts-mcp__speak"),
]


class Unexpected(Exception):
    pass
MARKER = " hook"


def is_ours(handler: dict) -> bool:
    command = str(handler.get("command", ""))
    return "tts-mcp" in command and command.rstrip().endswith(MARKER)


def without_ours(settings: dict) -> dict:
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
            remaining = [handler for handler in handlers if not (isinstance(handler, dict) and is_ours(handler))]
            if remaining:
                kept.append(dict(group, hooks=remaining) if len(remaining) != len(handlers) else group)
        if kept:
            hooks[event] = kept
        else:
            del hooks[event]
    if not hooks:
        del settings["hooks"]
    return settings


def with_ours(settings: dict, binary: str) -> dict:
    hooks = settings.setdefault("hooks", {})
    if not isinstance(hooks, dict):
        raise Unexpected("hooks is not a JSON object")
    for event, matcher in EVENTS:
        group = {"hooks": [{"type": "command", "command": f'"{binary}"{MARKER}', "timeout": 10}]}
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
    parser.add_argument("--settings", type=Path, default=Path.home() / ".claude" / "settings.json")
    parser.add_argument("--binary", default="$HOME/.local/bin/tts-mcp",
                        help="the tts-mcp the hooks run; $HOME is expanded by the hook shell")
    parser.add_argument("--uninstall", action="store_true")
    parser.add_argument("--dry-run", action="store_true", help="print the new settings instead of writing them")
    arguments = parser.parse_args()

    path = arguments.settings.expanduser().resolve()
    original = path.read_text() if path.exists() else "{}\n"
    try:
        settings = json.loads(original)
    except ValueError as error:
        print(f"{path} is not valid JSON ({error}); nothing changed", file=sys.stderr)
        return 1
    if not isinstance(settings, dict):
        print(f"{path} does not hold a JSON object; nothing changed", file=sys.stderr)
        return 1

    try:
        updated = without_ours(json.loads(original))
        if not arguments.uninstall:
            updated = with_ours(updated, arguments.binary)
    except Unexpected as error:
        print(f"{path}: {error}; nothing changed", file=sys.stderr)
        return 1
    text = json.dumps(updated, indent=2, ensure_ascii=False) + "\n"
    if arguments.dry_run:
        print(text, end="")
        return 0
    if json.loads(text) == settings:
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
