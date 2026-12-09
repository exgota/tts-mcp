# tts-mcp: spoken notifications for coding agents on Apple Silicon

Hear when your agents finish, fail or need you, without watching the screen. `tts-mcp` runs
[Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) locally on Core ML inside one Swift binary:
no Python at run time, no cloud, no open ports, and parallel agents never talk over each other.
Claude Code's lifecycle hooks trigger it deterministically, at no token cost, and agents that want
to say something specific get a `speak` MCP tool.

**0.2 ms** tool return · **~40 ms** to first sound · **90 MB** RAM at rest · **0.99%** word error rate on developer jargon · **10** parallel agents, zero overlap · [full benchmarks](docs/benchmarks.md)

## Install

Requires an Apple Silicon Mac with macOS 15 or later and Xcode 26 or later (the Command Line
Tools alone lack a macro plugin the build needs).

```sh
curl -fsSL https://raw.githubusercontent.com/exgota/tts-mcp/main/Scripts/install_from_source.sh | bash -s -- --hooks
```

This builds the binary on your Mac (ad-hoc signed, no developer certificate), downloads the 355 MB
model pack from [Hugging Face](https://huggingface.co/exgota/tts-mcp-models) and checks every file
against a SHA-256 manifest, starts a `launchd` user agent, and adds the Claude Code hooks to
`~/.claude/settings.json` (other hooks and settings are kept, and the previous file is saved
beside it). Leave out `-s -- --hooks` to skip the hooks. The first start takes about 15 s while
Core ML compiles for your chip.

Test it:

```sh
~/.local/bin/tts-mcp say "The build passed."
```

<details>
<summary>Install from a git clone, update, or uninstall</summary>

```sh
git clone https://github.com/exgota/tts-mcp.git && cd tts-mcp
Scripts/install_service.sh --hooks   # install or update, with the Claude Code hooks
Scripts/install_service.sh           # the same without the hooks
Scripts/uninstall_service.sh         # also removes the hooks; keeps ~/.config/tts-mcp
```

`TTS_MCP_MODEL_REPOSITORY` and `TTS_MCP_MODEL_REVISION` select another model repository or
revision, and `TTS_MCP_ARTIFACT_DIRECTORY` installs from a local copy of the pack. Every file is
checked against `Scripts/model_manifest.sha256` wherever it comes from.

</details>

## Connect your agent

The hooks need nothing more. For the `speak` tool, add `~/.local/bin/tts-mcp` with the argument
`mcp` as a stdio MCP server named `tts-mcp`, then restart open agent sessions. Keep that name: the
hooks recognize the agent's own `speak` calls by it (`mcp__tts-mcp__speak`), so a turn the agent
already announced stays quiet.

```sh
# Claude Code
claude mcp add --scope user tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp

# Codex
codex mcp add tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp
```

- **Cursor:** add to `~/.cursor/mcp.json` (replace `YOU` with your username):
  `{"mcpServers":{"tts-mcp":{"command":"/Users/YOU/.local/bin/tts-mcp","args":["mcp"]}}}`
- **T3 Code:** Settings → MCP servers → command `~/.local/bin/tts-mcp`, argument `mcp`.

<details>
<summary>Or paste this setup prompt into your agent</summary>

```text
Install tts-mcp, a local text-to-speech MCP server for macOS, and connect it to this client.

1. Run this and wait for "tts-mcp is ready" (the first build and model download take a few
   minutes). If it fails, show me the last 20 lines of output and stop.
   curl -fsSL https://raw.githubusercontent.com/exgota/tts-mcp/main/Scripts/install_from_source.sh | bash -s -- --hooks
2. Register a stdio MCP server named tts-mcp, at user scope, with the absolute path of
   ~/.local/bin/tts-mcp as the command and the single argument mcp:
   - Claude Code: claude mcp add --scope user tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp
   - Codex: codex mcp add tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp
   - Cursor: add it under "mcpServers" in ~/.cursor/mcp.json, keeping any servers already there
   - T3 Code: use your MCP server settings tool if you have one; otherwise tell me to add it
     under Settings → MCP servers
3. Run: ~/.local/bin/tts-mcp say "tts-mcp is installed."
4. Tell me to restart this session so the speak tool appears.
```

</details>

<details>
<summary>Tell agents when to speak (AGENTS.md / CLAUDE.md snippet)</summary>

```text
When I ask to be notified, or when a long task finishes, fails, or is blocked on me, call the
speak tool with one short sentence in plain spoken English, starting with the project name.
Use priority "urgent" only when I must act now.
```

</details>

## What you hear

With the hooks installed, every Claude Code session on the Mac announces itself, including the
ones T3 Code starts. Each event starts `tts-mcp hook`, which decides in a few microseconds in its
own short-lived process and exits.

| Event | What you hear |
| --- | --- |
| Permission request, or a question that blocks the agent | Urgent: "tts-mcp needs your approval to run a command." |
| The turn stopped on an error | Urgent: "tts-mcp stopped on a rate limit." |
| Turn finished in under 5 s | Nothing: you are watching |
| Turn finished in 5 to 20 s | The chime |
| Turn finished after more than 20 s | The chime and one line: "tts-mcp: The build passed and the release is tagged." |
| The agent already called `speak`, or background work is still running | Nothing |
| A repeat within 3 s of the same turn's last announcement, unless it is louder | Nothing |
| You type a new prompt | Whatever is playing fades out |

The project is the main checkout's folder name, also from a git worktree. The spoken line is the
opening of the agent's final message, without markdown, code or links, cut at a clause after 20
words, with "It has a question for you." when the message asks one.

**A new prompt stops the voice.** You are back at the keyboard, so the alert that is playing fades
out over 30 ms and waiting alerts are dropped, except urgent alerts of other sessions, which still
play. Silence follows about 80 ms after the prompt's hook fires.

**Silence guards.** Just before an alert plays, the daemon checks the moment: through speakers
nothing plays while another app records from the microphone (a call, a dictation), and through
headphones only the chime does. While a Focus is on, every alert is one step quieter. With
`headphones_only`, speakers get the chime and no words. Nothing is polled between alerts.

<details>
<summary>Other agents: Codex hooks</summary>

`tts-mcp hook` reads Claude Code's hook events. For Codex, plain `say` hooks in
`~/.codex/hooks.json` work; trust them with `/hooks`:

```json
{
  "hooks": {
    "Stop": [
      { "hooks": [{ "type": "command", "command": "$HOME/.local/bin/tts-mcp say 'Codex finished.' >/dev/null 2>&1", "async": true }] }
    ],
    "PermissionRequest": [
      { "hooks": [{ "type": "command", "command": "$HOME/.local/bin/tts-mcp say --urgent 'Codex needs your approval.' >/dev/null 2>&1", "async": true }] }
    ]
  }
}
```

</details>

## Settings

`~/.config/tts-mcp/notifications.json` is read on every event and before every alert, so edits
apply at once. Every key is optional; these are the defaults, with example quiet hours and voices:

```json
{
  "chime_only": false,
  "quiet_hours": { "start": "22:00", "end": "07:30" },
  "summarizer": "first_sentence",
  "silent_under_seconds": 5,
  "summary_over_seconds": 20,
  "summary_timeout_seconds": 2.5,
  "interrupt_on_prompt": true,
  "duplicate_cooldown_seconds": 3,
  "respect_focus": true,
  "microphone_guard": true,
  "microphone_guard_exemptions": [],
  "headphones_only": false,
  "project_voices": {
    "tts-mcp": "am_adam",
    "~/Projects/site": "bf_emma",
    "billing": "af_heart:0.5+am_adam:0.5"
  }
}
```

- `chime_only` never speaks; alerts that would speak play their chime. During `quiet_hours` every
  alert is one step quieter: speech becomes the chime and the chime becomes silence. A Focus adds a
  further step.
- `duplicate_cooldown_seconds` of 0 turns the repeat check off. Approval requests are never
  treated as repeats.
- `microphone_guard_exemptions` takes bundle identifiers or process names (as `tts-mcp status`
  shows them) of apps that hold the microphone open all the time.
- `project_voices` gives each project its own voice, so you know which project spoke before the
  words register. A key is a project name, or a path starting with `/` or `~` that covers the
  session's folder or its main checkout; the longest matching path wins over a name. A voice that
  is not installed falls back to the default.

To see a decision without sound (a dry run still keeps the turn record, so use a made-up session):

```sh
echo '{"hook_event_name":"PermissionRequest","session_id":"x","cwd":"'$PWD'","tool_name":"Bash"}' \
  | ~/.local/bin/tts-mcp hook --dry-run
```

<details>
<summary>Guard details</summary>

| Guard | Default | When it applies | Effect |
| --- | --- | --- | --- |
| `microphone_guard` | on | another app records from the microphone | through speakers nothing plays; through headphones only the chime |
| `respect_focus` | on | a Focus is on (Do Not Disturb, Work, Sleep and so on) | one step quieter, like `quiet_hours`; the two add up |
| `headphones_only` | off | the output is not headphones | the chime, no words |

- **Microphone.** Core Audio lists each audio client and whether it is recording (macOS 14.2 and
  later), so music on a headset that also has a microphone does not count, and the daemon's own
  playback never does.
- **Focus.** macOS records each Focus that is on in `~/Library/DoNotDisturb/DB/Assertions.json`.
  The daemon, started by launchd, may not read that folder, so every client reads it and sends the
  answer with its request. Where neither can read it, Focus counts as off.
- **Headphones.** Bluetooth outputs, and the built-in output while it plays to the headphone jack,
  count as headphones. Built-in speakers, USB, HDMI and AirPlay count as speakers.

`tts-mcp status` (and the `tts_status` tool) shows what the guards see now under `listening`, and
each recent alert's `loudness` and `guardReason`.

</details>

<details>
<summary>On-device summaries with Apple Intelligence</summary>

`"summarizer": "foundation_models"` asks Apple's on-device model (macOS 26 or later with Apple
Intelligence on; nothing runs in the cloud) for a six to ten word line instead of the message's
opening. It takes 0.7 to 1.0 s per summary, so the hook hands it to a detached copy of itself and
returns at once. Its lines are crisper on messy openings, but in testing one in eight stated a
decision that was never made, so it is opt-in. It falls back to the opening sentence when the
model is unavailable, slower than `summary_timeout_seconds`, or returns markup.

</details>

## How it compares

| Tool | Speaks custom text | Runtime | Parallel agents | Local and offline |
| --- | --- | --- | --- | --- |
| **tts-mcp** | Yes (Kokoro-82M and a developer-jargon normalizer) | Single Swift binary (Core ML), Claude Code hooks and MCP | Queued daemon, sub-millisecond return | Yes, no open ports |
| [VoiceMode](https://github.com/mbailey/voicemode) | Yes (two-way voice chat: Whisper and Kokoro or OpenAI) | Python (`uv`) with local Whisper/Kokoro services or the OpenAI API | Built for two-way conversation | Optional local services |
| [peon-ping](https://github.com/PeonPing/peon-ping) | No (pre-recorded game sound packs) | Shell hooks or MCP with an audio player | Sound events per hook | Yes |
| [claude-tts-mcp](https://github.com/mitchthestonky/claude-tts-mcp) | Yes (Kokoro-82M) | Node.js and a Python virtual environment | Spawns Python and `afplay` per call | Yes |

**Why Core ML instead of MLX or FluidAudio?** `tts-mcp` builds on
[kokoro-coreml](https://github.com/mattmireles/kokoro-coreml)'s staged packages, placed for
quality: FP32 duration and pitch on the CPU, FP16 decoder and vocoder on the Neural Engine. On the
same M4 Mac the staged packages synthesized a 3 s clip in about 72 ms against 100 ms for
[FluidAudio](https://github.com/FluidInference/FluidAudio) and loaded in under 1 s against 34 s.
Upstream `kokoro-coreml` benchmarks also show 3.5 to 9.8 times faster synthesis and 47 to 77% less
memory than MLX on Apple Silicon Macs; see [docs/benchmarks.md](docs/benchmarks.md).

## CLI and pronunciation

Agents get `speak(text, voice?, speed?, priority?)`, which returns at once, and `tts_status()`.
From a shell:

```sh
tts-mcp say "The build passed."
tts-mcp say --urgent --voice af_bella "The deploy failed."
tts-mcp say --output alert.wav "Rendered to a file, not played."
tts-mcp status
```

Voices: `af_heart` (default), `af_bella`, `am_adam`, `bf_emma`, or a blend such as
`af_heart:0.6+af_bella:0.4`. A `speak` call without a voice uses the project's voice from
`project_voices`. Set `TTS_MCP_VOLUME` (0 to 1) in the environment of the MCP server, `tts-mcp say`
or the hooks to lower the volume for that client.

Pull request numbers, versions, `camelCase`, `kebab-case`, `snake_case`, units and common developer
acronyms are normalized automatically. Add your own in `~/.config/tts-mcp/lexicon.json`, picked up
without a restart: `substitutions` replace a written word with words to say, and `phonemes` give a
word's sounds in Kokoro's alphabet.

## Docs and credits

- [Architecture, engineering choices and installed files](docs/architecture.md) ·
  [Benchmarks and how to rerun them](docs/benchmarks.md)
- Built on [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) (hexgrad) and
  [kokoro-coreml](https://github.com/mattmireles/kokoro-coreml) (mattmireles), including its port of
  FluidAudio's English phonemizer (`Sources/SpeechEngine/Vendored/`), with benchmark transcription
  through [FluidAudio](https://github.com/FluidInference/FluidAudio), all Apache-2.0. See
  [NOTICE](NOTICE) and [LICENSE](LICENSE).
