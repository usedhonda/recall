# Stream Independence Contract

**Status: BINDING. Ruled by the project owner on 2026-07-20. Any change to this contract
requires explicit owner approval — it must never be altered as a side effect of another task.**

## The rule

Every stream shown as a toggle on the top screen (RecordingView `contextStreamsBar`) is an
**independent channel**. Each toggle is the *sole* authority over its own stream:

| Toggle (top screen) | Stream | Sole authority |
|---|---|---|
| Audio (`mic.fill`) | Microphone recording (engine, keep-alive, audio session) | Audio toggle / `userStopIntent` |
| Location (`location.fill`) | Location capture + location POSTs | Location toggle |
| Health (`heart.fill`) | HealthKit queries + health POSTs | Health toggle |
| Glasses (`sunglasses.fill`) | Glasses photo handoff import + media upload | Glasses toggle |
| Media (`music.note`) | NowPlaying observation | Media toggle |

Stopping one stream must never stop, gate, defer, or degrade another. Concretely:

- `RecordingStateManager.userStopIntent` and `LaunchContext.shouldStaySilent` belong to the
  **recording lane only**. They may gate: engine start/stop, BackgroundKeepAlive, audio
  session activation, and recording auto-start on launch. Nothing else.
- Location, health, media, glasses, and the upload queues must never reference
  `userStopIntent` or `shouldStaySilent`. (Enforcement check: `grep -rn userStopIntent recall/`
  must only hit RecordingViewModel / RecordingStateManager / LaunchContext / RecallApp /
  ChannelStatusReporter.swift (read-only observer for the channel-status heartbeat);
  same idea for `shouldStaySilent`.)
- A background (silent) launch suppresses **recording auto-start only**. All independent
  streams start on every launch, silent or not (`RecallApp.startIndependentStreams()`).
- Stopping recording does not stop the upload queue: chunks already recorded keep draining.

- An OFF from Control Center / App Intents saves `userStopIntent` in the same step
  (`RecordingStateManager.applyExternalToggle`), and an OFF that arrives while the engine is idle
  still invalidates a start waiting in its retry back-off.
- Opening the app does not turn recording on over a stored stop (owner ruling 2026-10-31): the stop
  lasts until an explicit ON from the Audio toggle, Control Center or App Intents. With no stored
  stop, recording still starts on launch.
- A deployment launch with `RECALL_PRESERVE_OFF=1` and a stored stop stays silent for that process,
  including after the scene becomes active; the independent streams still start.

## Why this is binding (incident history)

- 2026-07-10: a background relaunch read `userStopIntent=true` and tore down location —
  arrival notification delayed 2.5h.
- 2026-07-19/20: recording stopped at 12:04; the then-current gates suppressed location for
  **33.5 hours** while the owner physically moved Chiba → Tokyo. All of it was lost.
- Owner ruling (2026-07-20): "全部独立してくれないと困る。ヘルスデータなど、なんのために
  トップページに独立したボタンが並んでいるんだ。勝手に仕様をかえるな。" The top-screen
  toggles ARE the spec; the backend cross-wiring was an unauthorized spec change.

## Channel-status heartbeat (server contract)

So the server can tell "intentionally off" from "broken", recall reports channel state
(no coordinates, no health values) to the existing telemetry endpoint:

- `type: "channel_status"`, channels: `audio | location | health | glasses | media`,
  state: `active | gated_by_user`, plus per-channel `since` (ISO8601 UTC).
- Send on every state **edge**, plus once per hour in every state (since 2026-10-14, so the
  outbox capacity diagnostic keeps arriving while everything is normal and silence is never
  mistaken for health). The location POSTs remain the liveness signal for the location lane.
- The same payload carries whether the audio switch is actually being honoured (added
  2026-09-17, agreed with oc-general): `audio_state` = `recording | listening |
  blocked:<reason> | stopped:user | stopped:internal`, `audio_state_since` (when that
  *health class* began — listening and recording count as one, "capturing", so a sentence
  does not send a message), and `last_chunk_at`. A change of health class is an edge.
  The owner's stop always reads `stopped:user`; otherwise a live engine (listening, recording,
  paused) means the switch is on even if the shared `isRecording` mirror is stale (2026-10-14:
  the mirror read false for hours while the engine captured). The hourly repeat keeps a long
  outage from ageing past what the server trusts.
  Reasons besides the refusal codes: `interrupted` (no alarm), `interruptionNotEnded` (open for
  10 minutes) and `inputMuted` (the engine runs but iOS delivers only zeros).
  The server alarms when `blocked:*` or `stopped:internal` lasts 10 minutes; `stopped:user`
  is information only, because the owner switches recording off on purpose. Mapping and its
  tests: `AudioStateSignal`.
- Receiver side (gateway `vibeterm-telemetry` ext, alert suppression, viewer display) is owned
  by the oc-general lane; the payload contract's canonical copy lives in oc-general
  `docs/contracts/`. Changes go through that contract doc, both lanes in agreement.

## Review checklist for future changes

Before merging anything that touches gating, launch paths, or send paths, ask:

1. Does any new guard reference a flag owned by a *different* stream? → contract violation.
2. Does a launch path start recording without the recording lane's own authority? → violation.
3. Does stopping stream X change observable behavior of stream Y? → violation.
4. If a gate must be "conservative", conservativeness may not create new cross-stream
   coupling — ask the owner instead of wiring streams together.
