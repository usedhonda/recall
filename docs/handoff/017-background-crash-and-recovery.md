# Handoff: background crash, recovery after opening, OFF that stays OFF, disk load

- Goal / why: the owner approved four app fixes on 2026-12-23 after a full review: the app ends
  in the background, recording comes back late after the app is opened, OFF does not fully stop a
  stream, and two stores rewrite or scan far more than they change.
- Scope: `HubRawStream`, `HubDurableOutbox`, `LocationManager`, `RecordingViewModel`,
  `SmartRingStore`; pull requests #13, #17 and #18.
- Explicitly out: pull requests #11, #15, #16 and #20; the `openclaw-plugin/` copy; the bound on
  ring capture files; recording coordinates taken at upload time instead of capture time.
- Retained recordings: the owner had the 2,329 files (269.5 MB, up to 2026-11-12) without a server
  receipt deleted on 2026-12-23. A local one-time build removed exactly the listed names and sizes
  (0 skipped, 0 failed, 0 left), then the published build went back on. Do not use `devicectl device
  copy to --remove-existing-content` for this: in a rehearsal it emptied the whole domain, not only
  the destination folder.
- Status: deployed to the owner's phone 2026-12-23 20:32 JST; open: recording on that build, and days of
  background running without a new crash report

## Findings and changes

| Finding (evidence) | Change |
| --- | --- |
| All 25 crash reports on the phone end in `HubRawStream.flush`. The actor accepts calls while a batch is being admitted, so two flushes sent the same batch and the second removed items that were already gone. | One flush per route at a time; the running one takes what arrives meanwhile. |
| After a refused start the retry wait grows to 30 minutes, and opening the app did not reach it. | `RecordingRetryLadder`: opening the app ends the wait and starts the ladder over. |
| Location OFF kept the last position until the process ended, so uploads still carried it. | OFF forgets the position; a fix already on its way is ignored. |
| 257,000 retained outbox rows (403 MB): four full scans per admission, 28 per usage report, twice a minute. | Per-lane totals kept by temporary triggers, and an index over rows still owed. |
| `smart-ring-history.json` (8.9 MB) was rewritten 5 to 12 times per sync. | `smart-ring-history/history.sqlite`, one row per record; the JSON is imported once and kept. |
| Review: Control Center stores its OFF before the notification arrives; a retry or the health monitor could start the engine in between and hide the OFF. The first correction could store a new ON as an OFF. | One stored value is the switch and only the owner's ON and OFF write it (`docs/audio-lifecycle.md`). |
| Review: an OFF from Control Center during a start or its retry wait left the audio session active, and a quick ON after it could leave the engine without a monitor. | Whoever finds the OFF stored first carries it out (a start, the retry loop, the health monitor); an OFF over an idle engine also gives the session back. |
| A process deployed over a stored OFF never reached the recovery on opening, also after the owner had turned recording on again. | Opening the app asks for recovery before the launch rule is applied. |
| Review: a failed first start was retried by the engine as well as the retry loop; the engine's own retry captures without the watchdog and ends the loop. | The retry loop is the only owner. |
| Review: an OFF that arrives while Location or Health is reading, or before a due location heartbeat runs, did not stop that send. | Both check the switch again before a new send. |

Pull requests taken in, reviewed against the same contract: #13 (cancelling one location upload no
longer cancels Health), #18 (media uploads survive an interrupted process), #17 (saved Location,
Health and Glasses OFF survive a relaunch). Added on top: media queue recovery keeps trying, and
the glasses switch below.

## Decisions

- The phone had a stored Glasses OFF of unknown origin (the last tap is older than the logs), while
  every build so far showed and ran the stream as ON. Honoring the switch would have turned it off by
  the update alone, so that value is dropped (`AppSettings.dropUnheededGlassesOff`); an OFF set by
  this build is marked and stays. Location, Health and Media were stored ON.
- The app used to answer its own write of the flag Control Center shows with a second `start`, which
  cut the first one short after one attempt. A single `start` lasts for all its attempts, so on
  opening the app the location drain and the other streams no longer wait for it. What the server
  hears at launch is unchanged: the silent launch path starts the streams and sends the first channel
  status before the scene is active, in every launch in the phone's logs and in the simulator.
- Region enter and exit events still send while a stop is being processed: greetings must not be
  late, and regions are unregistered by the same OFF.
- The outbox totals live in the connection's temporary schema. The file format is unchanged, so an
  older build can open it.
- The pending index is built on the first lease, not when the outbox opens: opening runs on the main
  actor and the build reads the whole table once.
- `HubDurableOutbox` keeps its own SQLite helpers. Moving it onto `SQLiteFile` would have changed
  the delivery path without a behavior reason.
- The reminder for a recording stop that lasts days is sent by the Mac mini watchdog (once a day,
  09:00 to 21:00 JST, never for an owner stop), not by a phone notification.

## Rejected options

- `GROUP BY lane` for the count: SQLite copies every body and receipt into a sorter first.
- Keeping the ring archive as JSON and saving less often: a crash between saves would lose the
  frozen batch identity.
- Falling back to full scans when the outbox totals cannot be kept: the totals live in memory, so a
  full disk does not affect them, and an event already stored is accepted without them.

## Validation

- Simulator (iPhone 15, iOS 17.5): the full `recallTests` target passes, 192 tests.
- Removing the flush guard reproduces the phone's crash message in `HubRawStreamTests`; removing
  `forgetPosition()` fails `LocationOffTests`.
- The app itself, launched in a clean simulator with a stored audio stop: Location, Health and
  Glasses switched OFF stay OFF after a relaunch, the stale Glasses OFF is dropped once, and no
  engine starts.
- The same app driven with Control Center's own two values and notification, microphone denied: an
  ordinary launch calls `start` once (twice before); an ON whose notification is handled
  between the two values starts it; a deployment launch over an OFF stays silent. With a start that
  cannot succeed, opening the app ends the retry wait in that deployed process too, and an OFF
  during that wait deactivates the audio session. An OFF stored without any notification ends the
  recording within 5 s.
- The phone's own ring archive (10,000 records) imported in the simulator: same order, times and
  queue state, and every record encodes to the same bytes as before. The copy was deleted.
- Outbox, old and new code on the same generated 257,000-row file on a Mac: usage report about
  1,300 ms to under 1 ms, admission 145 ms to 0.8 ms, lease 35 ms to 0.7 ms; every count and byte
  total equal. First count per process about 160 ms, index build about 310 ms once.
- Ring archive with 9,900 records in the simulator: one save wrote 5.9 MB before; now a repeated
  download writes nothing, five new records 60 KB, one admitted batch 88 KB.

On the phone (2026-12-23, build 6d91f5d, first two minutes, recording off by the owner):

- Installed 20:32:47 JST, launched by 20:32:52 with the stored stop kept: `userStopIntent=true`, silent
  launch, no engine start, one process, no error line.
- Location, Health, Media and Glasses started ON; the server received `stopped:user` for audio and
  `active` for the other four. Hub receipts arrived on the gps, health, status and raw lanes.
- The first ring sync created `smart-ring-history/history.sqlite` with 10,000 records; the old JSON
  is still there.
- Not observed yet: recording switched ON, recovery on opening the app, and the crash staying away.

## Known limits, unchanged here

- A media upload the server accepted just before the process ended is sent again; before #18 it
  stayed in the uploading state for good. `/ingest-media` has no agreed idempotency key.
- Media OFF also reports "not playing", which the automatic microphone switch reads in HFP mode.
- The Audio toggle in the app shows the engine, not the switch: while a failed start waits for its
  retry it reads OFF, and a tap starts again instead of switching off (Control Center can switch it
  off). What the toggle shows is visible UI, so this is a proposal to the owner.
- Health OFF stops every send at once; an aggregation already running finishes its local reads.
