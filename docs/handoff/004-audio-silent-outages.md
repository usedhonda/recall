# Handoff: audio-silent-outages

> Historical checkpoint. Current upload accounting, server/runtime observations and
> remaining verification boundaries: [handoff 005](005-upload-outcomes-and-hub-reconciliation.md).
> Older "pending" and server configuration statements below are not current status.


- Goal / why: recall records everything the owner says so Chi can remember the day. On
  2026-09-17 three stretches were found where recording stopped **without anyone being able
  to see it** (one of them possibly deliberate) — the app stays alive, telemetry keeps flowing, and only the audio is gone.
- Scope: recording engine start/stop paths, audio session recovery, telemetry fields.
- Status: state signal **shipped** 2026-09-17 on the owner's GO (`0ad913f`, `8013f02`) and
  verified end to end — `channel_status sent: HTTP 200 audio=listening` on the device, arrival
  confirmed in oc-general's channel-status.json. Their receiver (storing the fields, the
  10-minute alarm, the note in Chi's context) is being rolled out on their side. No change to
  the Audio tile. The server-side 50% drop (hole 3) is with oc-general and the owner.

## Stretch 1 — recording stopped from the Audio tile, then off for ~77 h

**Not necessarily a fault.** The owner stops recording themselves at times, for battery
(2026-09-17). The log proves which control stopped it, never why. An earlier version of this
note called these mis-taps; that was an assumption and it is withdrawn.

What is established: opening the app auto-starts recording, and within 1-3 seconds the Audio
tile stopped it.

| when (UTC) | foreground + auto-start | stop |
|---|---|---|
| 09-13 09:54:56 | yes | 09:54:58 `Engine stopped (user)` |
| 09-15 04:19:35 | yes | 04:19:38 `Engine stopped (user)` |
| 09-16 06:23:58 | yes | 06:23:59 stopped, 06:24:00 restarted and stayed |

Why the tile, not Control Center: `Engine stopped (user)` has exactly two callers, and the
Control Center path (`handleExternalToggle`) always logs `External toggle: stopping
recording` first. That line is absent; the only other caller is the tile
(`RecordingView.swift`, `viewModel.stop()`).

Server side agrees (oc-general): 09-13T01Z to 09-16T06Z, no POST /ingest at all, while the
5-minute HEAD /ingest kept arriving — app alive, recording off.

Still worth knowing: opening the app already starts recording, so "open the app and turn
recording back on" asks for a tap that stops it. If recording needs to come back, bringing the
app to the front is enough.

## Hole 2 — another app takes the audio session and recall cannot take it back

`Interruption — pausing`, then `resume blocked — cannotInterruptOthers (bg)` on every retry
until the owner brings recall to the front. During both episodes iOS reported other audio
playing on nearly every attempt (09-17: 27 of 29; 09-13: 11 of 12), and on 09-17 the
interruption ended with `shouldResume=false`. Which app it was is not logged.

- 09-13 05:02Z-05:54Z (then hole 1 took over)
- 09-17 01:19Z-03:08Z

## Hole 3 — the server discards half of what arrives

VoiceLog's `max_queued: 2` (config.local.yaml, oc-general's side). On 09-16 recall uploaded
256 chunks and got 200 for every one; 127 reached the database. 129 evicted as
`newer_arrived`, 116 trimmed. Order of arrival, not content, decides. This conflicts with
the owner's 09-13 ruling that input must not be reduced; oc-general is raising it.

## Shipped (agreed with oc-general, owner GO 2026-09-17)

First real payloads: at launch `stopped:internal` for one minute (the first tick beat the
engine start), then `listening`. That one-minute blip is exactly what the 10-minute threshold
is for. While not capturing, the status repeats hourly so the server's two-hour staleness rule
never hides an ongoing outage; capturing sends nothing in its steady state.

Add to the telemetry POST:

    audio_state:       "recording" | "listening" | "blocked:<reason>" | "stopped:user" | "stopped:internal"
    audio_state_since: ISO8601
    last_chunk_at:     ISO8601

The server alerts on `blocked:*` or `stopped:internal` lasting N minutes (N = 10 to start,
raised if it proves too short) — neither is the owner's choice. `stopped:internal` normally
lasts seconds while an engine is rebuilt, so only a long one alarms; recall rewrites the state
to `blocked:<reason>` whenever iOS refuses a resume, which means a `stopped:internal` that lasts
10 minutes is a recall bug, and the server's alert says so.
`stopped:user` is **information, not an alarm**: the owner turns recording off on purpose, and
what the server needs is to tell "recording was off" apart from "nobody spoke", not to nag. Also
count the stretches where the detector's peak stayed below the start threshold, so missed
quiet speech becomes measurable (it is otherwise invisible: unrecorded audio gets no label).

A guard that ignores a stop tap right after an auto-start was considered and dropped: it would
block exactly the deliberate battery stop the owner makes.

## The detector (context)

Measured on the surviving half of 09-16, same hours as the 09-13 baseline: real speech 50% ->
100% at 11h UTC (215 segments), 44% -> 100% at 12h (15). Details:
`docs/handoff/002-vad-collapse.md`.

## 2026-10-03: the session was refused with `!pri`, and the engine was rebuilt for nothing

First interruption captured with the diagnostics added on 2026-09-18: at
13:38:57Z, app in the background, the input route gone and another app playing, three resume
attempts failed with `NSOSStatusErrorDomain 561017449 '!pri'` (insufficient priority). That
code was not classified as a refusal, so it went through `restartEngine()` and a hard reset,
left the engine idle (`stopped:internal`), and nothing could restart it from the background.
Recording stayed off for about 17 hours, until the app was opened (2026-10-04 06:35Z).

Fix `57e5415`: `AudioSessionManager.activationRefusal` classifies `!int` and `!pri` as
"refused — wait", the engine parks `.paused` with the existing backoff, and the server sees
`blocked:<reason>` (`blocked:insufficientPriority`) instead of `stopped:internal`. `'what'`
(media-server fault) is still treated as an engine fault. Not yet observed live: it needs the
next real interruption. The owner decided against a local notification; the cause stays
readable in the device log (reason, foreground/background, route) and in the hourly status.

## 2026-12-23: the recovery itself was ending the recording

Recording was off for more than four days (since 12-18 15:44Z) and for about 82 hours from
12-14 11:28Z. Neither was an engine fault. All activity logs still on disk (2026-10-09 to
2026-12-23) show the same rule:

- **iOS refuses every activation the app forces on its own in the background.** Watchdog
  retries: 0 of 886. Route-change retries: 0 of 20. Restarts: 0 of 11. Forced resumes of a
  stuck pause: 0 of 7.
- **An interruption left alone comes back.** Every interruption of a live engine whose "ended"
  notice arrived resumed on the first attempt while in the background: six short ones (1 to
  16 s) and three long ones (2, 18 and 67 minutes).

Two of our own actions turned a pause into an outage:

1. **Zombie restart.** While another app uses the microphone iOS keeps our engine running and
   feeds it zeros. After 30 s the watchdog restarted the engine, and the restart was refused:
   4 of 4. One 20-second spell that stayed under the limit healed by itself.
2. **Touching the session during an interruption.** About 10 s in, the watchdog resumed the
   silent keep-alive player. When that succeeded (`ka=true`), "ended" never arrived for that
   interruption and iOS refused the microphone from then on: 4 of 4. In the three long ones iOS
   refused the player as well (`ka=false`), "ended" arrived, and recording came back: 3 of 3.
   Reading: playing re-activates the session, so iOS takes the interruption for over. **This is
   a correlation, not proof:** the split coincides with the refusal code (`!int` against
   `!pri`), so the kind of interrupter could explain it too. Unproven until seen live.

Fix: `AudioRecoveryPolicy`. In the background a muted engine is held, and an open interruption
is left alone, keep-alive included. The old recovery still applies in the foreground, and
opening the app settles either case at once. The server is told `blocked:inputMuted` while the
engine is held, and `blocked:interruptionNotEnded` once an interruption has been open for 10
minutes, so neither can pass for listening or for a call in progress.

What to look for in the log: `Input muted — holding the engine`, then `Input mute over after
Ns — input returned by itself`; and `Interruption — pausing`, then no `Keep-alive resumed`
before `Interruption notice: ended` and `Resumed after interruption`.

The fix for the interruption has worked when, after a background `Interruption — pausing`, the
`WD paused` lines keep coming about every 10 s and `ended` and `Resumed` follow. If "ended"
never comes, the reading above is wrong for that interrupter; the outage is then no longer than
before, and is reported as `blocked:interruptionNotEnded`. Waiting without the player does not
suspend the app while location is on: from 12-19 to 12-23 it ran with no audio at all and never
went more than 313 s without a log line.

Not covered: an engine that stops by itself in the background (one case, 10-12 05:20Z, two
seconds after a resume), and a background relaunch by iOS. Both still need the app to be opened.
