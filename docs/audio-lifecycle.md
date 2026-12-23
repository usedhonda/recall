# Audio capture lifecycle ownership

Recall uses one shared serial teardown barrier for stop, route, interruption, retry,
and engine replacement. Normal processing finalization is joined by that barrier.
Tap admission is closed under a lock before removing the tap and draining its accepted ring tail;
the drain uses the hardware rate captured when that tap was installed.

Writer, reservation, buffers, and capture metadata are detached before asynchronous
encoding. The queued owner retains them until `finish()` and reservation release have
completed, even if the originating engine is released. A stop invalidates the capture
generation synchronously; VAD, admission, URL generation, and other suspended work must
check that generation before mutating the new lane. New capture waits for old processing
and finalization before resetting the ring or VAD.
Watchdog and recovery delays capture their generation before sleeping and reject
cancelled/stale wakeups. Mic-switch waits also carry the ViewModel operation
generation, so a later Audio Stop cannot be undone by an old HFP fallback.
Resume callers recheck that the lane is still paused after joining teardown;
only the first successful caller resets the ring and installs a replacement tap.

In the background the lane does not give up what it still holds (`AudioRecoveryPolicy`): iOS
refuses a forced activation there, and the attempt forfeits the resume it would have allowed. A
running engine that delivers only zeros is held, not restarted. While an interruption is open
nothing touches the session, the silent keep-alive player included, until iOS reports its end.
Both are settled at once when the app comes to the front. Evidence:
`docs/handoff/004-audio-silent-outages.md` (2026-12-23).

When recording fails to start at all, `RecordingRetryLadder` paces the attempts: 10 s growing
to 30 min, without a cap. Coming to the front ends the wait in progress and starts the ladder
over, because that is when iOS grants the microphone; before 2026-12-23 it did not reach the
wait, so recording could stay off for up to 30 minutes after the app was opened. A new start
takes over from a loop left waiting by an earlier one. The loop is the only owner of a failed
first start: the engine does not also retry by itself, because capture started that way would run
without the watchdog and the health monitor.

The owner's switch is one stored value, `userStopIntent`. Only the owner's ON and OFF write it:
the Audio toggle in the app (`turnOn`, `turnOff`) and Control Center (`applyExternalToggle`).
Launches, the retry loop, the health monitor and the Control Center notification only read it, and
`start` does nothing over a stored stop. `isRecording` is what Control Center shows; writing it
notifies nobody. While both values decided and the app answered its own writes, a start finishing
just after an OFF hid that OFF, an ON read half written was stored as an OFF, and opening the app
after a launch called `start` twice.

Control Center stores its switch before the notification reaches the app. Whoever finds an OFF stored
first carries it out: a start, the retry loop or the health monitor. An OFF that finds no engine
running ends what is pending: the suspended start, the retry loop, the silent player and the audio
session, which would otherwise hold a Bluetooth route. An ON that comes before the scene has handed
over the model container is carried out when it does.

Short-chunk policy is unchanged: at most 0.5 s is discarded, below the configured minimum
is held pending, and forced pending finalization discards buffers under 3 s. Encoding or
resampling failures record an explicit audio-original gap; hardware-rate bytes are never
silently presented as valid 16 kHz output.

Deterministic tests cover detached-owner single finish/release, stale admission release,
shared teardown ordering, and accepted-tail/old-tap rejection. Delayed-caller tests
exercise cancellation, Stop superseding an HFP wait, and two waiters admitting
only one resume. They are not evidence of live recording stop/restart, AVAudioEngine real-time callback deadlines or full on-device interruption behavior.
Those require actual device logs and lifecycle acceptance.
