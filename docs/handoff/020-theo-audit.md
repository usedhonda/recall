# Handoff: audit of the ten improvement measures

- Goal / why: the owner asked whether the ten measures were really finished, or had stopped at
  research and reports. Every earlier claim was checked against code, a rerun or data, and what could
  be finished here was finished.
- Scope: pull requests #21, #22 and #23 (the earlier work), and every open pull request for measure 08.
- Explicitly out: merging or closing anything, settings, installing on the phone. Files the open pull
  requests change were left to them: `AudioRecordingEngine` (#11), `project.yml` and the Meta SDK
  (#15, #16), the extension's queue (#20), the location and health OFF paths (#21), and
  `RingBufferStreamTests` (#23).
- Status: review

## Verdicts

| # | Measure | Earlier claim | What the audit found | Now |
| --- | --- | --- | --- | --- |
| 01 | Ten times faster | 77x, from a Python table with batched answers | Not applicable: the app leases one row, sends one request and stores one receipt. On the real classes the health ledger was the outlier. | Changed and tested here, effect on the phone open |
| 02 | Rework into tests and AI tasks | Regression tests and a rubric | The three `StreamOffRaceTests` are real. The rubric was scored only by its author. | Tests done, AI evaluation open |
| 03 | Keep and search AI history | `git log` search | That searches commits, not conversations. | Search done here, retention needs the owner |
| 04 | Waiting time | Queue delay of the task tool | Tool time was never measured. | Done here |
| 05 | CPU and memory from start to end | A simulator run of a few seconds | Six resource reports from the phone had been missed. | Causes done here, long phone trace open |
| 06 | How to hand over material | 91% fewer tokens at equal accuracy | Three of the six answers were NO, so a model that always says NO scores 3/6; the index scored 4/6. One question carries the claim. | Open |
| 07 | Unused code | One candidate | About 35 unreferenced declarations. | Done here |
| 08 | Open pull requests | Order #20, #16, #15 | Confirmed by running them. | Done here, merging is the owner's |
| 09 | Mutation tests | Four hand-picked mutants | A sweep of nine files found behavior no test noticed. | Done here |
| 10 | CI history | No CI exists | 0 runs in three months, 0 workflows, no check runs on `main`. | Not applicable, verified |

## Measurements

### 01: health ledger

One HealthKit page against 8,000 entries, real classes, debug build on the Mac:

| | Logical writes | Time |
| --- | --- | --- |
| One JSON document (before) | 3,184 KB | 1,880 ms |
| One row per entry (now) | 29 KB | 159 ms |

The machine was busy, so the times are rough; the byte counts are not affected. Not yet on the phone.

Also measured and **not** adopted: write-ahead logging for the outbox. For one event (store, lease,
acknowledge) it cuts physical writes from about 240 KB to 60 KB, but logical writes, which the phone's
daily limit appears to count, only from about 110 KB to 80 KB. That does not justify changing the
durability mode of the delivery queue without a power-loss test. Revisit if the limit is reported again.

### 05: what the phone's own reports say

Six reports, 2026-12-13 to 12-20, matched to the symbols of the build that wrote them:

- Three CPU reports, one of which ended the process: full scans in the outbox. Fixed on `main` before
  this audit (`4d9c12e`).
- Three disk reports, each over 1 GB in a day: the ring history was 71 and 77 of about 100 samples in the
  two largest. Fixed before this audit (`ee3b713`). Next were the outbox, the health ledger (measure 01)
  and a file of finished uploads that was rewritten empty on every queue pass (fixed here, not yet on the phone).

No new report since the 2026-12-23 deployment. Three days without one is not proof.
`telemetry_upload.log` on the phone is 32 MB and has no rotation; it is reported here, not changed.

### 04: where agent time goes

`scripts/work-history.py waits`, 12 sessions from 2026-12-23: 6,820 s with at least one tool running.
Reading and searching take the largest share (434 calls, median 0.7 s, longest 401 s), then device and
remote calls and git; builds and tests take 787 s.

The pure logic tests now run on the Mac without an app build: nine files in 42 s on a machine with a load
average near 100 (`scripts/mutation-sweep.py --baseline`). SwiftPM did not finish building one of those
files in two minutes at a similar load, so the script calls the compiler directly. Same class, both already
built once: `JumpGateTests` takes 2.0 s this way and 23.8 s through the simulator.

### 08: open pull requests

- #20: on `main`, stopping the extension's worker during a send loses the queue (3 rows queued, 0 left).
  The branch keeps them; its four browser tests pass.
- #15 and #16 together with this branch build for the simulator, with SwiftNIO 2.101.1 and no Meta SDK
  reference in the generated project.
- #11 conflicts and its fixture no longer compiles against `main`, which already guards stopped captures by
  generation. One of its scenarios has no test on `main`: a tail of 0, 0.25, 2 and 4 seconds at the moment of
  a stop. Check that before retiring it.
- All of #15, #16, #20, #21, #22 and #23 merge cleanly with this branch, and none of the files they change
  uses a declaration removed here. The joint build of #15 and #16 predates that removal.

### 09: mutation sweep

`scripts/mutation-sweep.py` changes one operator, constant or statement at a time and runs the tests that
should notice. Of 599 changes, 457 are caught and
75 do not compile. 67 survive, each listed in the script with its reason: 47 change nothing a caller can
see, 14 matter but cannot be shown by a unit test on the Mac (locks between threads, a power loss, the app's
own delivery service), and 6 are exact limits left untested. The script fails on any other survivor. The
whole run takes six minutes.

What had no test, and has one now:

- The raw stream's own flush, its retry after a refusal, and the event encoding.
- The flight rule of `JumpGate`: its test used a distance that passes on speed alone, so it stayed green
  with the rule removed.
- The outbox: item, byte and original limits, whether an original matches what is stored, how much reclaiming
  removes, refusal reports, upgrading an earlier file.
- The outbox: a locked file or a corrupt row is reported, never taken as stored or delivered.
- The departure window: the late result of an earlier fix leaves the current one alone.
- The delivery ledger: what a batch owes, retention of 64, one identity for each health delivery.
- The health ledger: deletion followed by the same reading, and later pages after a reopen.

## Records this replaces

- `019-theo-experiments.md` (#23): its 77x for measure 01 and its 91% for measure 06 do not hold, as above.
- #21: its description still calls the work incomplete, although its last commit finished it.

## Decisions

- `StorageManager` was never called since it was written, so removing it changes no retention behavior. The
  live path is the owner's capacity rule in `OriginalCapacity`.
- The old `health-sample-ledger.json` is read once and stays on the phone. An older build would start
  from that file again and could repeat samples, which readers dedupe by `uuid`.
- Kept although unreferenced: members reached through protocols, enum cases that name stored values, and
  the completion path for background uploads that older builds may still have in flight.

## Open issues / risks

- A fresh checkout cannot run `xcodegen generate` (2.44.1): the optional include of `.local/project.yml`
  is treated as required. An ignored file containing `{}` works around it. `project.yml` is in the range of
  #15 and #16, so it was not changed here.
- 02 and 06 need a model other than the author to answer the tasks. This run was not allowed to start one,
  and an on-device attempt was declined. 06 also needs balanced answers, a run without any material, and
  excerpts chosen by the model instead of beforehand.
- 03: Claude keeps about 30 days here and Codex about 16 months. Half a year needs the owner to raise
  `cleanupPeriodDays`. Kept as they are, a year of transcripts would be on the order of 100 GB; `zstd -10`
  made a sample 9.6 times smaller. An archive of compressed copies is the proposal, not something this
  change does.

## Next steps

1. Owner: merge order #20, #16, #15, then #21; decide on conversation retention.
2. After the next deployment, compare the phone's daily writes with the reports above, and take a trace of
   several hours for CPU, memory and battery.
3. Run the tasks of 02 and 06 with a separate model.

## Commands run

- Simulator (iPhone 15, iOS 17.5): the full `recallTests` target passes, 237 tests; the tests that
  depend on timing also pass 20 times in a row.
- `scripts/check-contract.sh`: PASS. `Package.resolved` is unchanged.
- `scripts/mutation-sweep.py`: see measure 09.
- Not verified: anything on the phone. This change is not installed there.
