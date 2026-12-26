# Backlog reconciliation and runtime observations

Snapshot 2026-12-26, main b49b293. Acceptance requires a disposition and
remaining check per item, measured work with observable output, and separate
claims for fixtures and devices. No app, configuration or extension changes.

## 08 — Open work

The tracker returned three open issues and five draft PRs. No assignees on
any of the eight. All three issues were updated Oct 10, #11 Oct 23, #15,
#16 and #20 Nov 9, #21 Dec 26 (UTC). These fields cannot establish who is
working locally. Read the issue discussions and compare PR heads against
their merge bases, then check the behavior on main.

| Item | Disposition on main | Evidence and next verification |
| --- | --- | --- |
| #8 GPS queue | Resolved in code | 95ba5f1, eff32b4 and 7736175 separate scheduling from delivery and gate frozen retries. TelemetryUploader reconciles Hub IDs. TelemetryBatchLedgerTests covers missing tasks and mixed ACKs. b879fef and the rounded GPS outbox test cover old clocks. Check an interrupted background transfer through relaunch and match fresh IDs at the receiver. |
| #9 health2 | Resolved in bundled receiver | 95ba5f1 and 3881ba9. handler.js awaits persistHealth2State before accepting structured Health. handler-health and health2-persistence tests exercise failed writes and GPS independence. Installed receiver version and real receipt path remain unverified. |
| #10 Audio stop | Resolved in code | 87711f5 and b64c4b7. AudioRecordingEngine closes admission and drains before replacement. AudioLifecycleOwnershipTests exercises old-rate originals, late admission and detached finish. Check a real interrupted chunk through final file closure. |
| #11 3b7d9df | Duplicate of #10 fixes, conflicting | Its generation, tail and finalize barriers target 6a0c984. Main also tests cancelled resumes and replacement waits. Compare the old extracted fixture for any extra assertions before retiring it. Do not overlay the old engine. |
| #15 41d9406 | Still applicable | project.yml links three DAT products, with no tracked Swift use. The draft removes the package, lock entry and MWDAT plist dictionary. Verify a clean build and file handoff on hardware, including any implicit SDK initialization. |
| #16 332aec6 | Still applicable | The tracked lock still resolves SwiftNIO 2.97.1. The draft adds a 2.101.1 floor and updates resolution. Verify clean resolution and the linked dependency graph after regeneration. No claim of reachable exploitation or current advisory completeness. |
| #20 88f6216 | Still applicable | Since 3b21580, chrome-extension/background.js queues after failure and lib/queue.js deletes all rows before retry. The draft persists before fetch and ACKs stable keys, retaining the two-hour expiry. Test worker termination, concurrent additions and duplicate acceptance. Its API still treats an empty successful response as success. Confirm the receiver contract. |

Priority **#20** first for an existing data-loss window, **#16** second for
dependency maintenance with unconfirmed runtime exposure, **#15** third for
removing unused linkage after a hardware check. For 07, the source scan
(`git grep -E 'MWDAT|MetaWearables' -- '*.swift'`) and manifest comparison
support #15. No second removal patch. #15 and #16 share project.yml and
Package.resolved, so regenerate and verify resolution together before integration.

#21 at 0fa34e1 contains the tests and rubric despite a stale draft description.
Its manager seams, StreamOffRaceTests and evaluation file stay on that branch.
This change also avoids #11's engine, fixture, contract and pipeline docs,
#15/#16's build files and #20's entire Chrome extension.

## 06 — Evidence supplied to the four tasks

Manual source-coverage comparison against #21's four groups of a–d criteria.
Use the same questions for both packets. Credit only explicit support for an
answer, including what cannot be concluded. The worked answers are excluded.
This measures available evidence. The evaluator already saw the rubric and
references, so no blind model accuracy or causal format effect can be inferred.

A is the full handoff 017 (8,859 bytes). B is 6,685 bytes at b49b293.
Concatenate these inclusive line ranges in order, prefixing each with its
repository path, colon, start-end and LF. Use the full path for each range.

- docs/handoff/017-background-crash-and-recovery.md 15–16, 22–22, 78–81, 92–98
- docs/stream-independence.md 29–40
- recall/App/RecallApp.swift 94–100
- docs/pipeline.md 127–140
- Tests/recallTests/HubDurableOutboxTests.swift 91–109
- Tests/recallTests/HubRawStreamTests.swift 30–48
- Tests/recallTests/DurableOffAndChannelAckTests.swift 128–140

| Task | A | B | Supported answer and distinction |
| --- | --- | --- | --- |
| Audio OFF | bc | abcd | A shows GPS receipts after silent launch, possibly queued. B adds the explicit ON rule and independent startup in RecallApp plus the binding contract. |
| Timeout | — | abcd | A's exceptional deletion gives no general ACK rule. B separates attempted transmission, transport and validated receipt. Retain bytes on timeout. testOriginalReceiptMismatchRetainsAndValidACKPersistsBinding checks the wrong length. An attempt cannot prove delivery. |
| Overlap | acd | abcd | A describes actor reentry, double removal and arrivals during admission. B asserts one in flight and exactly 0 through 5 in order, including the late 5. Neither establishes uptime. |
| Stop during recovery | abcd | abcd | Stored OFF defeats late starts and interrupts retry. Independent streams continue. Simulator retry evidence goes beyond the phone's observed silent start. |

A supports 9/16 criteria and one full task. B supports 16/16 and four full
tasks. Supply contract excerpts and executable assertions with the incident.
Selection changes content as well as size. A controlled independent response
comparison requires separate evaluators, excluded from this run.

## 05 — Simulator load probe

Run in a dedicated clean worktree with an empty simulator and no provisioning.
Use a disposable fixture under the simulator's temporary directory. The probe
does not start sensors or use a transport. Production code runs inside the
hosted XCTest process, so background app and test framework work can contribute.

```sh
set -e
mkdir -p .local
test -e .local/project.yml || printf '{}\n' > .local/project.yml
probe=Tests/recallTests/RuntimeLoadProbe.swift
test ! -e "$probe"
cp scripts/RuntimeLoadProbe.swift "$probe"
trap 'cmp -s "$probe" scripts/RuntimeLoadProbe.swift && rm "$probe" && xcodegen generate' EXIT
xcodegen generate
xcodebuild -project recall.xcodeproj -scheme recall -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 15,OS=17.5' \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  -only-testing:recallTests/RuntimeLoadProbe build test > .local/load.log 2>&1
grep -E '^(START|LOAD|PENDING),|TEST SUCCEEDED' .local/load.log
```

START gives process age through test entry (mach timebase converted to ns),
user + system CPU ns (getrusage), RSS and charged write bytes (proc_pid_rusage).
LOAD gives label, elapsed ns, CPU ns, end RSS bytes, charged write delta bytes,
and net fixture file size change in bytes. PENDING gives encoded body bytes per
route. CPU ms divided by elapsed ms times 100 gives percent of one core.
Charged writes include transient data and may lag. Net growth misses rewrites.
RSS is a sequence of endpoints, not an allocation peak or a leak measurement.

Each route builds and persists 100 envelopes with empty JSON metadata, adding
64 KiB per Audio or Glasses original. Route-specific test budgets isolate the
five paths. Ring merges the same 60 decoded records twice. Reopen adds a second
connection over 500 rows. Recovery leases and validates synthetic receipts for
100 GPS then 100 Health rows to zero pending bytes. Capture admits 300 × 512
floats without pacing. Stop closes tap admission, rejects a stale write and
reads the final 48,000 samples. Both quiet windows request five seconds.

| Phase | Wall ms | CPU ms | RSS MiB | Written KiB | Growth KiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| startup | 2893.784 | 1411.453 | 276.41 | 4 | 0 |
| open | 5.969 | 5.060 | 276.73 | 132 | 28 |
| idle | 5050.452 | 532.895 | 265.86 | 0 | 0 |
| audio-original | 420.658 | 357.342 | 292.22 | 14940 | 8608 |
| gps-delivery | 211.561 | 175.355 | 292.83 | 7760 | 52 |
| health-snapshot | 216.390 | 178.548 | 293.67 | 7688 | 52 |
| glasses-original | 422.286 | 338.706 | 313.03 | 16940 | 8608 |
| now-playing | 216.655 | 183.233 | 313.94 | 8176 | 48 |
| ring-60 | 16.905 | 13.530 | 314.78 | 96 | 48 |
| ring-0 | 0.145 | 0.163 | 314.78 | 0 | 0 |
| reopen | 0.639 | 0.677 | 314.86 | 0 | 0 |
| recover-gps-delivery | 328.872 | 274.293 | 316.97 | 16064 | 16 |
| recover-health-snapshot | 346.312 | 296.580 | 319.14 | 16028 | 0 |
| capture | 8.416 | 8.468 | 319.33 | 0 | 0 |
| stop-read | 2.736 | 2.739 | 319.52 | 0 | 0 |
| stopped | 5002.246 | 163.192 | 289.77 | 0 | 0 |

One Debug run, arm64 iPhone 15 simulator, iOS 17.5. Encoded pending bytes
in route order were 8,772,570 / 31,570 / 32,470 / 8,773,170 / 31,670.
Startup precedes fixture creation. The idle and stopped intervals used 10.6%
and 3.3% of one core. The earlier window can include launch work. This is
neither evidence that Audio caused the difference nor a steady-state estimate.

1. Investigate transaction costs first. GPS admission charged 7,760 KiB for
   52 KiB growth. Recovery charged 16,064 KiB for 16 KiB growth. Health shows
   a similar pattern without GPS fresh-first ordering. HubDurableOutbox uses
   synchronous FULL and separate BEGIN IMMEDIATE transactions for each lease
   and ACK. Trace journal writes and compare equal-size batches with crash
   replay before changing any boundary. Preserve durability and lane isolation.
2. Profile original encoding and retention. Glasses had the largest write
   delta, Audio the highest CPU among admission bursts. Both hash and base64
   encode 6.25 MiB of source data each, then hash the envelope. Sample
   allocations in a reversed-order run before attributing the RSS rise to
   either route. The largest observed RSS fell by about 30 MiB after stopping.
3. Defer further ring optimization. Replay added zero records and charged
   zero writes. Repeat with a large archive before generalizing.

This does not reproduce the 257,000-row historical benchmark or establish
a 10× target. It excludes microphone/VAD, BLE, HealthKit, media callbacks,
actual connectivity changes, final audio encoding and radio cost. The fixture
ends in seconds. A phone power or all-day stability claim needs a separate
recording-safe trace with foreground/background and connectivity timestamps.
No phone operation or live upload was used for measurement.

## 09 — Additional mutation after #21

The prior overlap mutation exercised successful admission. A different failure
is losing the prefix when the outbox refuses admission. On an isolated copy
of b49b293, insert `pending[route]?.items.removeFirst(batch.count)` immediately
before `noteFailure(route)` in HubRawStream.flush's catch. Run the simulator
test with `-only-testing:recallTests/HubRawStreamTests/testARefusedBatchIsKeptAndTheNextFlushSendsIt`.
The first admission throws a simulated disk-full error. After appending 3,
the mutant delivered [3] instead of [0, 1, 2, 3]. The original passed. This
is one additional killed mutant, not a general mutation score. The mutation
was temporary and the production source was restored byte for byte.
