# tts-mcp: spoken notifications for coding agents on Apple Silicon

Hear when your agents finish, fail or need you, without watching the screen. `tts-mcp` runs
[Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) locally on Core ML inside one Swift binary:
no Python at run time, no cloud, no open ports, and parallel agents never talk over each other.
The lifecycle hooks of Claude Code and Codex trigger it deterministically, at no token cost, and
agents that want to say something specific get a `speak` MCP tool.

**0.2 ms** tool return · **~40 ms** to first sound · **90 MB** RAM at rest · **0.99%** word error rate on developer jargon · **10** parallel agents, zero overlap · [full benchmarks](docs/benchmarks.md)

## Install

Requires an Apple Silicon Mac with macOS 15 or later and Swift 6.2 or later, which comes with the
Command Line Tools (`xcode-select --install`) or Xcode 26.

```sh
curl -fsSL https://raw.githubusercontent.com/exgota/tts-mcp/main/Scripts/install_from_source.sh | bash -s -- --hooks
```

This builds the binary on your Mac (ad-hoc signed, no developer certificate), downloads the 355 MB
model pack from [Hugging Face](https://huggingface.co/exgota/tts-mcp-models) and checks every file
against a SHA-256 manifest, starts a `launchd` user agent, and adds the hooks to Claude Code
(`~/.claude/settings.json`) and, when Codex is installed, to Codex (`~/.codex/hooks.json`). Other
hooks and settings are kept, and the previous file is saved beside it. Codex runs a new hook only
after you approve it: open Codex and type `/hooks`. Leave out `-s -- --hooks` to skip the hooks.
The first start takes about 15 s while Core ML compiles for your chip.

Test it, then choose the voice and the volume by ear:

```sh
~/.local/bin/tts-mcp say "The build passed."
~/.local/bin/tts-mcp setup
```

`setup` plays each voice and volume you type and keeps the one you stop at. It also lists the
agents it finds and offers to add the hooks to one that has none.

<details>
<summary>Install from a git clone, update, or uninstall</summary>

```sh
git clone https://github.com/exgota/tts-mcp.git && cd tts-mcp
Scripts/install_service.sh --hooks   # install or update, with the Claude Code and Codex hooks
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
hooks recognize the agent's own `speak` calls by it (`mcp__tts-mcp__speak` in Claude Code,
`mcp__tts_mcp__speak` in Codex), so a turn the agent already announced stays quiet.

```sh
# Claude Code
claude mcp add --scope user tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp

# Codex
codex mcp add tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp
```

- **Cursor:** add to `~/.cursor/mcp.json`:
  `{"mcpServers":{"tts-mcp":{"command":"${userHome}/.local/bin/tts-mcp","args":["mcp"]}}}`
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
When I ask to be notified, or when a long task fails or is blocked on me, call the speak tool
with one short sentence in plain spoken English, starting with the project name. Use priority
"urgent" only when I must act now.

At the end of a long task, call speak once with when "turn_end" and the result in one or two short
spoken sentences: what happened, then what you need from me, if anything. Say it as you would
across the room. No project name, no file names, no lists.
```

The second paragraph is optional. Without it you hear the line tts-mcp takes from the final
message (see "What you hear"). With it you hear the agent's own line for the turns that are
announced; a short turn stays quiet either way. Each such call costs one more step of the agent's
model at the end of the turn.

</details>

## What you hear

With the hooks installed, the Claude Code and Codex sessions on the Mac announce themselves,
including the ones T3 Code starts. Each event starts `tts-mcp hook`, which decides in a few
milliseconds in its own short-lived process and exits.

Codex differs in four ways. It has no event for a turn that stopped on an error or for a question
outside a permission request, so those two are Claude Code's alone. It sends no thread title, so a
Codex session is named by its project, when that reads as words (see "The name"). With automatic
approval review on, it reports a permission request before its reviewer has answered, so you can
hear an approval that then needs nothing from you. And it reads its hooks from its own folder: a
Codex that another program runs with its own `CODEX_HOME` (a T3 Code managed account) does not
load `~/.codex/hooks.json`. `CODEX_HOME=<that folder> tts-mcp setup` adds the hooks there; whether
that program keeps them was not tested.

| Event | What you hear |
| --- | --- |
| Permission request, or a question that blocks the agent | Urgent: "Release audit needs your approval to run a command." |
| The turn stopped on an error | Urgent: "Release audit stopped on a rate limit." |
| Turn finished in under 5 s | Nothing: you are watching |
| Turn finished in 5 to 20 s | The chime |
| Turn finished after more than 20 s | The chime and one line: "The build passed and the release is tagged. Should I push it?" |
| The agent already called `speak` | Nothing |
| Background work is still running (Claude Code) | Nothing |
| A subagent, or a T3 Code delegate, finished the turn another agent gave it | Nothing: its result goes to that agent, which reports to you |
| A repeat within 3 s of the same turn's last announcement, unless it is louder | Nothing |
| You type a new prompt | Whatever is playing fades out |
| Another app is using the microphone | The chime now (none on speakers during a call); the line once the microphone has been free for 5 s, unless it is still in use after 2 minutes |

A message you send while a turn is still running joins that turn: its length is counted from the
prompt that started it, and what the agent said with `speak` before your message still counts.

**The line** is taken from the agent's final message in its own words, without markdown, code or
links. No model writes it. A second piece of code, which shares nothing with the one that picks
the sentences, checks each such line before it is sent: the line must be a few stretches of the
message, word for word, each new stretch starting where a sentence starts, with nothing passed over
inside a stretch except what is not read aloud (an aside in parentheses, code, a link's address).
A line that leaves a word out of the middle of a sentence fails, so "is complete" cannot come from
"is not complete". A line that fails is not spoken: you hear what the message asks of you, or just
that the turn finished.

The check cannot tell whether the best sentence was picked, and a sentence that is cut short can
lose its second half ("Should I merge it now, or wait for the nightly run?" may be said as "Should
I merge it now?"). `tts-mcp history` is for lines like that (see "CLI and pronunciation"). A line
the agent wrote itself with `turn_end` is said as written.

- First the outcome: the opening sentence, or the first sentence under a heading or label such as
  "Summary" or "TL;DR". An opening that only answers you ("You're right.", "Yes, and") is skipped.
  It is cut at a clause after 20 words. An aside in parentheses is left out, unless it is a clause
  that ends the sentence ("6 of 8 pass (two still fail on Safari)."), and a list that opens the
  message is said under its heading ("What is not done: the migration.").
- Then what the message asks of you, word for word: its closing question, or the sentence that
  says it needs you ("Which one ships is your call."). It is cut at a clause after 24 words. When
  the two pass 30 words together, the outcome keeps its first clause.
- A line the agent left with `speak` and `when: "turn_end"` replaces both.

**The name** before a line is the thread's title, so you know which thread to open. A title of up
to six words is said whole. A longer one is said by its opening clause, which is also what a thread
list shows of it: "Release audit: the full list of open items by owner" is "Release audit". When
another thread you prompted in the last hour opens the same way, the name is the clause after what
the two share, so "Research: M4 warm speed" and "Research: M4 streaming" are "warm speed" and
"streaming". A long title without punctuation stops where a phrase ends ("Update installs on Mac
mini and MacBook" is "Update installs on Mac mini"). A session without a title is named by its
project, the main checkout's folder name, when that reads as words ("harbor tide charts"). A
folder made only of abbreviations (`tts-mcp`) would be spelled out letter by letter, so such a
session goes unnamed. A finished turn's line is named only
when another thread spoke last or nothing was spoken for five minutes, so a thread you are
following does not repeat its name ("Fix the login: The build passed."). Approvals, failures and
turns with nothing to quote always name who they are from. `"announce_speaker": "always"` names
every line.

**A busy minute.** The first finished turn after a quiet spell is told in full. A turn of another
thread that finishes within 20 s of those words is told by its name and what it asks, without its
outcome: "Warm speed finished too. Should I run the streaming pass?" Turns that are waiting at
that moment are told in one line: "Also finished: Warm speed, Demo launch and Storage check. From
Warm speed: Should I run the streaming pass?" Approvals, failures, `speak` calls and lines the
agent left for the end of its turn are never shortened or combined.

**A new prompt stops the voice.** You are back at the keyboard, so the alert that is playing fades
out over 30 ms and waiting alerts are dropped, except urgent alerts of other sessions, which still
play. Silence follows about 80 ms after the prompt's hook fires. A line held for the microphone is
treated differently (below).

**Silence guards.** Just before an alert plays, the daemon checks the moment. While a Focus is on,
every alert is one step quieter. With `headphones_only`, speakers get the chime and no words. And
while another app records from the microphone (a call, a dictation), no new line is spoken.

**While the microphone is in use** the chime plays at once and the words are held. The exception is a
call on speakers: while Zoom, Teams, FaceTime or Webex is recording and the output is not
headphones, no chime plays, since the people on the call would hear it. A call in a browser is not
recognized, so it does get the chime.

- They are spoken once the microphone has been free for 5 s, so that a dictation app has time to
  turn your speech into text and send it. A use shorter than about a second is ignored: some apps
  only look at the microphone.
- A message you send in the same thread before then drops its held line, since you have moved on.
  A held approval request stays. Messages in other threads leave held lines alone, so replying to
  one thread does not lose what another finished. This holds with `interrupt_on_prompt` off too.
- If the microphone is still in use 2 minutes after a line was held, the line is not spoken. It is
  in `tts-mcp history`, whatever it was: a finished turn, an approval, a failure or a `speak` call.
- Lines that piled up are spoken in the order they arrived, approvals and failures first. Finished
  turns that come right after another thread's words are told briefly, in one line, as in a busy
  minute.

A `speak` call or `tts-mcp say` belongs to no thread, so no message drops its held line. The daemon
reads whether the microphone is in use four times a second; that opens no microphone and asks for
no permission.

**Other audio steps back.** While a line is spoken, the sound of other apps drops to 30% as the
chime starts and eases back over 0.8 s when the line ends or is cut off. This happens only when
another app has sound output running, and never while the microphone is in use or while Zoom, Teams,
FaceTime or Webex is playing. A chime on its own turns nothing down. Nothing is paused and no
permission is asked for. It rests on a private macOS call (`AudioDeviceDuck`): on a macOS without
it, lines play over other audio. `"duck_other_audio": false` turns it off.

## Settings

`~/.config/tts-mcp/notifications.json` is read on every event and before every alert, so edits
apply at once. Every key is optional; these are the defaults, with example quiet hours and voices:

```json
{
  "voice": "af_heart",
  "volume": 1,
  "chime_only": false,
  "quiet_hours": { "start": "22:00", "end": "07:30" },
  "announce_speaker": "on_change",
  "silent_under_seconds": 5,
  "summary_over_seconds": 20,
  "interrupt_on_prompt": true,
  "duplicate_cooldown_seconds": 3,
  "respect_focus": true,
  "microphone_guard": true,
  "microphone_guard_exemptions": [],
  "headphones_only": false,
  "duck_other_audio": true,
  "project_voices": {
    "tts-mcp": "am_adam",
    "~/Projects/site": "bf_emma",
    "billing": "af_heart:0.5+am_adam:0.5"
  }
}
```

- `voice` and `volume` (0 to 1) apply to every alert; `tts-mcp setup` sets both by ear, and
  `tts-mcp setup --voice am_adam --volume 0.6` sets them without asking, which is how to have an
  agent change them for you. A voice named in a `speak` call or in `project_voices` comes first.
- `chime_only` never speaks; alerts that would speak play their chime. During `quiet_hours` every
  alert is one step quieter: speech becomes the chime and the chime becomes silence. A Focus adds a
  further step.
- `duplicate_cooldown_seconds` of 0 turns the repeat check off. Approval requests are never
  treated as repeats.
- `duck_other_audio` turns other apps down while a line is spoken. `tts-mcp status` shows each
  spoken alert's `ducking`: that it did, or why not.
- `microphone_guard_exemptions` takes bundle identifiers or process names (as `tts-mcp status`
  shows them) of apps that hold the microphone open all the time. Without that, every line waits
  for such an app and is given up.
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
| `microphone_guard` | on | another app records from the microphone | the chime now, the words when the microphone is free; no chime on speakers during a call |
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

`tts-mcp status` (and the `tts_status` tool) shows what the guards see now under `listening`, the
alerts waiting for the microphone under `held`, and each recent alert's `loudness`, `guardReason`
and, when it was held, `heldAt`.

</details>

## How it compares

| Tool | Speaks custom text | Runtime | Parallel agents | Local and offline |
| --- | --- | --- | --- | --- |
| **tts-mcp** | Yes (Kokoro-82M and a developer-jargon normalizer) | Single Swift binary (Core ML), Claude Code and Codex hooks, and MCP | Queued daemon, sub-millisecond return | Yes, no open ports |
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
tts-mcp setup                        # voice, volume and agents, asked one at a time
tts-mcp history                      # the last finished turns' lines, and any given up
tts-mcp history --reject k3f9 --because "it skipped the question"
tts-mcp history --replay
```

Voices: `af_heart` (the built-in default), `af_bella`, `am_adam`, `bf_emma`, or a blend such as
`af_heart:0.6+af_bella:0.4`. A `speak` call without a voice uses the project's voice from
`project_voices`, else the `voice` setting. `TTS_MCP_VOLUME` (0 to 1) in the environment of the MCP
server, `tts-mcp say` or the hooks sets the volume for that client alone, over the `volume` setting.

**When a line was wrong.** `tts-mcp history` lists the lines that finished turns sent to be
spoken in the last two days, and the other lines given up while the microphone was in use, newest
first, each with a short name, where it came from and what the check found. What you heard can
differ: the daemon may put the thread's name first, tell the turn briefly with others, or play only
the chime; `tts-mcp status` shows how the last alerts were played and why, without their words.
`--reject` copies the latest finished turn's line, or the one whose name you give, with the message
it was taken from, to `~/.config/tts-mcp/rejected_lines/`, where it stays until you remove the
file. `--replay` runs today's rules over every rejected line and shows which now read differently,
so a change to the rules can be tried against the lines that were wrong before; whether the new
line is better is yours to judge. The messages are your agents' own words and stay on this Mac.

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
