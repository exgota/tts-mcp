# Architecture

```
agent hooks → tts-mcp hook ────────┐
agent → tts-mcp mcp (stdio) ───────┴→ ~/.local/share/tts-mcp/tts.sock → tts-mcp daemon (launchd) → default output
```

One Swift binary plays every role. A single `launchd` user agent (`tts-mcp daemon`) keeps the
Core ML models loaded, queues alerts from every agent and speaks them one at a time on macOS's
current default output. Urgent alerts go ahead of waiting normal ones.

Two kinds of client feed it, both short-lived and both returning at once:

- **Hooks.** Each lifecycle event of Claude Code or Codex starts `tts-mcp hook`, which reads the
  event from standard input, decides in a few microseconds whether it deserves silence, the chime or one
  spoken line, sends that to the socket and exits. A few bytes per session in
  `$(getconf DARWIN_USER_TEMP_DIR)tts-mcp-turns/` remember when the turn began, what was last
  announced, and a line the agent left for the end of the turn. The daemon remembers one thing
  for hooks: which session it last spoke for and when, so a finished turn's line is named only
  when its speaker changed. It decides that as the alert starts, because an alert the silence
  guards turned into a chime has named nobody.
- **MCP.** Each agent's MCP client starts `tts-mcp mcp`, a stdio server with the `speak` and
  `tts_status` tools that forwards requests over the Unix socket.

The silence guards (microphone, Focus, headphones) run in the daemon just before an alert plays,
so they apply to every client and see the moment the sound would start. An alert whose words wait
for the microphone leaves the queue after its chime, and returns to it, in its arrival order, once
the microphone is free. A call app recording while the output is speakers gets no chime, which would
reach the people on the call; dictation and headphones keep it. One that is given up goes into the spoken-line history, unless the hook has
put it there already.

## Engineering choices

Measured on a base M4 Mac mini (16 GB, macOS 27.0.1) with the release build.

- **Staged Core ML over FluidAudio.** Against [FluidAudio](https://github.com/FluidInference/FluidAudio)'s
  Kokoro pipeline, the staged static-shape packages from
  [mattmireles/kokoro-coreml](https://github.com/mattmireles/kokoro-coreml) were faster at every
  length (about 72 ms against 100 ms for a 3 s clip), loaded in under 1 s against 34 s, and used a
  fraction of the disk.
- **Placement.** Duration and pitch run in FP32 on the CPU; the decoder and vocoder run in FP16 on
  the Neural Engine; nothing runs on the GPU. Against the FP32 model, the 12-layer ALBERT inside the
  duration front loses 1.8 to 4.2 dB of signal-to-noise in FP16 on the Neural Engine (the loss comes
  from its output `d_en`; the text-encoder CNN beside it is fine), and the pitch back loses 10 dB.
  Pooled over 65 clips this placement scores 42.5 dB (worst clip 37.2), against 40.4 dB (worst
  35.7) for the earlier GPU placement.
- **Split decoder front.** The decoder front is the split Neural Engine package, one function per
  bucket. It costs 59 MB of disk over a single shared-weights package and is worth about 1.4 dB; it
  also lifted the worst clip from 30.6 to 37.2 dB.
- **Short bucket.** A 2 s bucket (80 frames, a one-row folded vocoder) serves alerts of two or
  three words. Its vocoder takes 33 ms against 45 ms for the 3 s bucket. The duration front has
  capacities for 32, 64 and 128 tokens, so a short text does not pay for a long one.
- **Bucket fitting.** A smaller bucket's vocoder takes about two thirds of the next one's time or
  less, and a typical alert overruns a bucket by a few frames. Alerts up to 12% over a bucket give
  up time from pauses and the final sound.
- **Leading silence stays.** The model mutes its first quarter second whatever it holds, so
  shortening that silence cuts off the first word.
- **Chime first.** The chime starts as soon as an alert reaches the front of the queue and the
  words are synthesized under it, so synthesis shorter than the chime (about a quarter second) is
  not heard.
- **After a quiet spell.** A throwaway pass wakes the Neural Engine under the CPU stages when the
  last alert finished more than 5 s ago; back to back it would compete with the stages it is meant
  to help. It reuses the loaded 3 s decoder, so it costs no extra memory.
- **Where the time goes.** A typical 3 s alert takes about 92 ms: duration 33, pitch 7, decoder 2,
  vocoder 45. The FP32 duration front is the largest stage. Called back to back it takes 11 ms, but
  between alerts it takes 25 to 35 ms, because the CPU has dropped to a low performance state. A
  spinner thread, a Neural Engine keep-alive loop, a matrix-engine pre-warm, thread quality of
  service, a real-time thread policy and an activity assertion, all inside the render, changed
  nothing measurable. Spinning before the timed window starts helps by 8 to 10 ms but is not
  honest, so it is not used.
- **Resting memory.** The 2 s and 3 s buckets stay loaded. The 7 s bucket loads when an alert needs
  it (a text length estimate starts the load under the duration stage) and unloads after 60 s
  without one. The pronunciation lexicon is held as sorted byte blocks instead of a dictionary of
  strings. A first alert longer than 3 s after the unload takes 50 to 90 ms longer.
- **Disk.** Core ML's compile cache keeps a full copy of the FP32 weights per function, so each
  capacity of an FP32 stage costs its weight size twice, once in the models and once in the cache.
  Two more duration capacities (48 and 96 tokens) saved about 1.6 ms for a typical alert and cost
  115 MB of cache, so they were dropped.
- **Hybrid generator (tried, not kept).** The hybrid generator in `mattmireles/kokoro-coreml`
  (Neural Engine convolutions, Metal kernels for the rest) takes a 7 s alert from 149 to 104 ms
  warm at the same signal-to-noise. It costs 160 to 175 MB resident (about 420 MB peak), loads
  340 ms slower and holds memory after it is unloaded, and it does not help 3 s alerts. A 7 s alert
  is rare, so the memory is not worth it.
- **Ducking.** While a line is spoken the daemon turns the other processes on the output device
  down with `AudioDeviceDuck`, a private Core Audio call that leaves the caller at full level and
  asks for no permission. It is looked up with `dlsym`, so a macOS without it costs only the
  ducking. Lowering the system volume would lower the voice too, pausing media breaks differently
  in each app, and per-app process taps need the System Audio Recording permission. The decision is
  made as the line starts to play, not when it is queued. A `defer` around playback gives the level
  back after the last word, an interrupt or an error, and the daemon's SIGTERM, SIGINT and SIGHUP
  handlers do so when it is stopped. After a crash or SIGKILL nothing of ours runs, and Core Audio
  is relied on to drop a process's ducking with the process.
- **Hooks in the foreground.** Claude Code kills background (`async`) hooks when it exits, which
  loses the last announcement of a session that ends after its turn (seen with `claude -p`). So the
  hooks run in the foreground.
- **A line for the end of the turn.** `speak` with `when: "turn_end"` reaches the MCP server, which
  knows neither the calling session nor whether the hooks are installed. So the server leaves a
  marker named after the text, and the PostToolUse hook, which knows the session, takes the line
  by removing the marker. The Stop hook speaks it in place of its own summary when the turn is
  announced. A marker nobody took within 3 s means no hook will, and the server speaks the line.
- **One line for a busy minute.** Over two weeks of this machine's transcripts, one finished turn
  in four ended within 30 s of another thread's. Holding every alert back for a window to see
  what else arrives would delay the common case, so nothing is delayed: the daemon speaks the
  first in full and combines only what piled up while it spoke, or what arrives before it has
  been quiet for 20 s. The hook sends the summary's request apart from its text for this.
- **A checker apart from the writer.** `SpokenSummary` picks the sentences of a line and
  `QuotationCheck` verifies the result. The two share no code: the check reads the message with
  its own scanner, which marks where sentences begin and what is not read aloud (asides in
  parentheses, code, link addresses, images, tags, web and mail addresses). A line holds when it
  is a few stretches of the message word for word, each after the first beginning where a
  sentence begins, with only unspoken words passed over inside a stretch. All 568 lines of the
  replayed turns hold, in one or two stretches. This establishes that no word was added, none was
  left out of the middle of a sentence, and no two half sentences were joined. It does not
  establish that the sentences were the ones worth saying, that a sentence cut at a clause still
  means the same, or that the punctuation is the message's. A line that fails is withheld and the
  turn says what it asks of the person, or only that it finished. The agent's own `turn_end` line
  is not checked. For what the
  check cannot see, each line is kept for two days with its message (`SpokenLineHistory`), and one
  the person rejects is kept for good as a case to replay against later rules.
- **Agent programs differ only at the edge.** The hook reads plain fields that Claude Code and
  Codex name alike (`session_id`, `cwd`, `hook_event_name`, `prompt`, `last_assistant_message`,
  `tool_name`, `tool_input`); Claude Code adds `session_title`, `notification_type` and `error`.
  The line and the triage read those fields and never ask which program sent them. What a
  program does differently is named where it is used: the events it has and where its hooks file
  is (`Scripts/install_hooks.py`, and `SetupCommand` for finding the file), the name it gives the
  `speak` tool (`mcp__tts-mcp__speak`, or `mcp__tts_mcp__speak` in Codex), Codex's `apply_patch`,
  and T3 Code's mark on a prompt another agent sent (`DelegatedTurn`). A program that sends other
  field names needs its own reader; this one covers programs that follow Claude Code's hook format.
- **A subagent is not the thread.** Codex and Claude Code run a subagent's hooks under the
  parent's `session_id` with an `agent_id`. Those events are ignored, apart from a permission
  request, so a subagent neither restarts the parent's turn nor silences it with its own `speak`.
- **A turn is told apart by its identifier.** A message sent while a turn runs fires the prompt
  hook again. Claude Code gives it the running turn's `prompt_id` and Codex its `turn_id`, and
  the next turn gets a new one, also after an interrupt, which sends no Stop. So such a message
  keeps the turn's start, and what an interrupted turn said or left to be said stays with it. A
  program that sends neither is read by its Stop: a prompt joins the turn until one arrives, so
  after an interrupt the next turn takes over the length, the `speak` call and the line.
- **No hidden marker in the message.** A line for the voice inside an HTML comment is invisible
  in T3 Code's markdown but printed by terminal clients, so the agent's line travels through the
  tool call, which every client shows the same way.
- **Focus from the clients.** macOS records each Focus that is on in
  `~/Library/DoNotDisturb/DB/Assertions.json`. That folder is privacy-protected: a process started
  by launchd gets "Operation not permitted", while the processes Claude Code and T3 Code start can
  read it. So every client reads it (about 0.2 ms) and sends the answer with its request; the daemon
  falls back to its own read.
- **Microphone per process.** Core Audio lists each audio client and whether it records (macOS 14.2
  and later), so music on a headset with a microphone does not count, and the daemon's own playback
  never does. A device-level check skips the per-process scan while no input device runs: about
  0.04 ms, against about 2 ms for the scan.
- **Held, not silenced.** An alert that only chimes while you dictate loses its line, and dictating
  is when agents finish. So the words wait. The daemon reads the microphone four times a second,
  also between alerts, because how long it has been in use (a use under 1 s is a probe) and when it
  was released (words wait 5 s after that) cannot be asked of Core Audio afterwards. With no input
  device running a reading costs about 0.02 ms of processor time. Polling was chosen over property
  listeners so that one tested read answers every question. The 2 minute limit is meant to outlast
  a dictation and not a call.

## Model pack

The models come prebuilt from [huggingface.co/exgota/tts-mcp-models](https://huggingface.co/exgota/tts-mcp-models)
(355 MB, tag `v1.2`). Nothing is compiled at install time, and every file is checked against
`Scripts/model_manifest.sha256` wherever it comes from.

`Scripts/model_export/export_models.sh <folder>` rebuilds the pack from the Kokoro-82M weights and
the pinned kokoro-coreml files (`Scripts/model_export/artifact_manifest.sha256`) in about 80 s after
downloads, and writes its manifest beside it. A rebuild gives byte-identical compiled programs
(`model.mil`) and weights; only Core ML compiler metadata differs (key order, a class name, an
analytics hash), so the published files and `Scripts/model_manifest.sha256` pin one specific build.
`Scripts/model_export/model_card.md` becomes the pack's `README.md`. To publish a new pack: build
it, copy its manifest to `Scripts/model_manifest.sha256`, upload the folder and tag it.

## Installed files

| Path | Purpose |
| --- | --- |
| `~/.local/bin/tts-mcp` | the binary (`mcp`, `daemon`, `hook`, `say`, `status`, `setup`, `history`) |
| `~/.local/share/tts-mcp/` | models, `tts.sock`, `daemon.log` (rotates at 1 MB), and a copy of `install_hooks.py` for `tts-mcp setup` |
| `~/.config/tts-mcp/lexicon.json` | pronunciation overrides, kept across updates and uninstall |
| `~/.config/tts-mcp/notifications.json` | voice, volume, hook and guard settings (optional), kept likewise |
| `~/.config/tts-mcp/rejected_lines/` | spoken lines you rejected, each with its message, kept likewise |
| `~/.claude/settings.json`, `~/.codex/hooks.json` | the hook entries, from `Scripts/install_hooks.py` |
| `$(getconf DARWIN_USER_TEMP_DIR)tts-mcp-turns/` | when each session's turn began and was last announced, and two days of spoken lines with their messages, and of lines given up unspoken; older lines are removed when the daemon starts and when a line is recorded |
| `~/Library/LaunchAgents/local.tts_mcp.daemon.plist` | `launchd` user agent, restarts 1 s after a crash |
| `~/Library/Caches/tts-mcp/` | the programs Core ML compiles for this Mac |
| `~/.local/src/tts-mcp/` | source checkout, when installed with `install_from_source.sh` |

The first start after an install or a macOS update takes about 15 s while Core ML compiles for the
chip. Later starts take 1 to 2 s.

## Limits

- Alerts queued or playing when the daemon is killed are lost.
- Held lines are in memory: one that waits when the daemon stops is lost.
- A held line is dropped only by a prompt the hooks report. An approval request or a question that
  you answer in the agent's own dialog, without sending a message, is still spoken afterwards.
- `speak` and `say` carry no session, so no prompt drops their held lines.
- With `interrupt_on_prompt` off, the hook still reports each of the person's prompts, as
  `cancelHeld`: the daemon then drops only that thread's lines that wait for the microphone.
- Once an alert has begun, a microphone that comes on does not hold it.
- A Focus started by a schedule or an automation was not tested; only one switched on by hand was
  seen in `Assertions.json`.
- A Bluetooth speaker cannot be told apart from headphones.
- `AudioDeviceDuck` is private: a macOS update may change or remove it. It has run on macOS 27.0.1
  only, and that Core Audio releases the ducking of a killed daemon was not tested.
- A meeting in a browser tab with the microphone off cannot be told from a video, so it is turned
  down while a line is spoken.
- An app that keeps its sound output running in silence counts as playing. If it is a call app,
  nothing is turned down while it does.
- Text is cut at 1,200 characters. This is for notifications, not audiobooks.
- The Codex hooks follow Codex's documented format (0.174) and were exercised with events of that
  shape, not yet by a Codex session. Codex runs a hook only after it is approved with `/hooks`,
  does not pass T3 Code's thread name to it (a delegate is known by its prompt alone), reports a
  permission request before its automatic reviewer answers, and reads `hooks.json` from
  `CODEX_HOME`, which a managed account sets to its own folder.
- One setting that cannot be read makes the whole settings file ignored, so the voice and the
  volume return to the defaults until it is corrected; `tts-mcp setup` names the problem.
- English only. Apple Silicon only: macOS 15 or later to run, Swift 6.2 or later (the Command Line
  Tools or Xcode 26) to build.
