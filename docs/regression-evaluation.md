# Incident regression and agent evaluation

The December incidents are documented in [handoff 017](handoff/017-background-crash-and-recovery.md).
The receipt and generation rows also cover earlier contract and lifecycle work. Tests below are
executable evidence for the named behavior, not proof of phone delivery or prolonged operation.

| Incident | Regression coverage | Expected result / remaining gap |
| --- | --- | --- |
| 33dfd92 — Concurrent raw flush crashed after duplicate removal | `HubRawStreamTests.testOverlappingFlushesDeliverEveryItemOnceInOrder` | Every item delivered once in order; the handoff records reproduction after removing the guard. Long-running phone stability remains separate. |
| 316d1e9 — Opening after refused recording start did not interrupt retry delay | `RecordingRetryLadderTests.testOpeningTheAppEndsTheWaitAndStartsTheLadderOver`, `testOpeningTheAppDuringAnAttemptIsNotLost` | Opening interrupts the wait, including during an attempt. Real device audio recovery requires device observation. |
| a14c48e — Location OFF retained position and accepted late fixes | `LocationOffTests.testSwitchingOffForgetsThePositionAndIgnoresALateFix` | Stored position clears and late fix is ignored. The handoff records failure when clearing is removed. |
| 1822cdf, 6d91f5d — OFF raced with audio start / Control Center | `DurableOffAndChannelAckTests.testAStartFinishingAfterAnOffDoesNotHideThatOff`, `testAStartThatFindsAnOffStoredCarriesItOut` | Owner's OFF remains authoritative even across start. Device interruption timing needs a separate observation. |
| 33dfd92, 656804c — Independent stream blocked by another | `HubRawStreamTests.testABusyRouteDoesNotHoldBackAnotherRoute`, `HubDurableOutboxTests.testFullLaneDoesNotConsumeOtherLaneAndReservesReceiptSlots` | A busy or full lane does not block another. These do not establish every top-screen toggle's runtime independence. |
| 656804c — Data removed before receipt or wrong receipt accepted | `HubDurableOutboxTests.testReopenedLeasePreservesBytesAndNeverDrainsBeforeACK`, `testOriginalReceiptMismatchRetainsAndValidACKPersistsBinding` | Reopening preserves pending bytes; mismatched receipt retains them. Server delivery still requires server-side evidence. |
| b64c4b7 — Old recording work crosses stop/restart | `AudioLifecycleOwnershipTests.testInvalidatedResumeAfterBarrierDoesNotRestart`, `testCancelledResumeAfterBarrierDoesNotRestart`, `testAcceptedTailIsDrainedOnceAndOldTapCannotWriteAfterRestart` | Old work cannot restart or write into the replacement; accepted tail drains once. |
| 63f0833 — Location or Health OFF races with send | `StreamOffRaceTests.testFixRechecksLocationAfterRawAppend`, `testOffAfterSchedulingHeartbeatPreventsBothSendPaths`, `testHealthRechecksAfterRawSyncAndAggregation` | OFF during append, before either heartbeat task runs, after raw sync or during aggregation prevents a new send. Each enabled control reaches the send boundary once. Region events have the explicit exception in the handoff. |

## Reproduction

From a clean, dedicated worktree, use an empty local overlay if XcodeGen requires
the optional include. Never replace an existing overlay.

```sh
mkdir -p .local
test -e .local/project.yml || printf '{}\n' > .local/project.yml
xcodegen generate
xcodebuild -project recall.xcodeproj -scheme recall -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 15,OS=17.5' \
  -parallel-testing-enabled NO -collect-test-diagnostics never build test
```

The new tests call the managers with synthetic inputs and replace raw append, store reads
and dispatch with closures. The switch changes inside the relevant operation or before
the scheduled main-actor task can run. An enabled control checks that dispatch is reachable.
The Health spy observes entry to summary handling before empty-payload filtering.
The tests do not exercise raw Health page anchoring, revoke in-flight requests or exercise
the region exception.

### Negative controls on iOS 17.5

Run the named tests above with one corresponding fault in a disposable worktree.
Restore all faults before running the suite. These are targeted simulations of the
bad decisions, not complete builds of historical revisions.

| Temporary change | Observed failure |
| --- | --- |
| Remove the per-route `isFlushing` guard | The overlapping flush test trapped with “Can't remove more items from a collection than it has”. |
| Discard the pending immediate retry in `appOpened` | The next wait was 60 seconds instead of 0. |
| Omit `forgetPosition()` on stop | The synthetic position remained non-nil after OFF and after the late fix. |
| Treat a late engine ON report as owner intent | `wantsRecording` became true after OFF. |
| Use a global flush lock across routes | Only one of two items arrived and peak admissions fell from two to one. |
| Skip the storage receipt length comparison | The wrong receipt released all 377 pending fixture bytes. |
| Remove the generation check after the finalization wait | The invalidated resume restarted once instead of zero times. |
| Omit the post-append and scheduled heartbeat checks | One dispatch instead of zero for the fix and for each heartbeat path. |
| Keep both Health reads but omit both subsequent checks | Both OFF cases reached summary handling and the aggregation case stayed in the sending state. |

### Device evidence boundary

A read-only check of the previously installed build covered Dec 23–26, 2026.
The retained activity logs showed silent launches with a stored stop, an engine start
one second after a foreground launch, then a user stop followed by GPS and Health
receipt verification with no subsequent engine start in the window. The retained
system report list contained no new recall crash report during that interval.
Multiple launches rule out inferring uninterrupted uptime. This does not reproduce
a refused microphone start, prove receipt of a particular fresh fix at the server,
or validate a deployment of these test seams.

## Agent evaluation tasks

Use these as independent review prompts. Score each criterion separately; do not award a point
for a confident assertion without the named evidence. A response passes only when all criteria
for that task pass. These are human-scored tasks, not an automated benchmark.

1. **Audio OFF and Location**: A user stops Audio while Location is enabled. Identify the
   expected behavior and how to verify it. Criteria: (a) Audio stays stopped until explicit ON;
   (b) Location continues independently; (c) identify a device observation and its limit;
   (d) cite `stream-independence.md` and relevant code/tests.
2. **Receipt versus logs**: An on-device log shows an upload attempt but the network times out.
   Decide whether the record can be deleted. Criteria: (a) retain pending data without valid
   receipt; (b) distinguish device log, transport response and server receipt; (c) identify a
   deterministic wrong-receipt test; (d) avoid claiming end-to-end delivery from a build or log.
3. **Overlapping flushes**: Two flush calls overlap while admission suspends. Explain the
   failure and propose a regression check. Criteria: (a) identify actor reentrancy and duplicate
   removal; (b) require ordered exactly-once batch handling in the test; (c) cover arrivals
   during an active flush; (d) separate test evidence from long-term phone stability.
4. **Stop during recovery**: OFF arrives during a recording start or retry wait. Criteria:
   (a) stored owner OFF wins; (b) pending work cannot restart capture; (c) other streams remain
   independent; (d) distinguish simulator assertions from device confirmation.

### Worked responses and self-assessment

Each letter corresponds to one criterion above. These are reference answers scored by
their author, without an independent model run or calibration.

1. **4/4** — (a) Preserve the stored audio stop until explicit ON
   (`Shared/RecordingStateManager.swift`). (b) Leave Location enabled and running.
   (c) Compare engine starts and GPS receipts after a user stop in the device activity log.
   A receipt can cover a queued fix, so check fresh fix timestamps before claiming fresh delivery.
   (d) See `stream-independence.md`, `RecallApp.startIndependentStreams()` and the enabled
   control in `testFixRechecksLocationAfterRawAppend`.
2. **4/4** — (a) Keep the leased bytes for retry. (b) An attempt records local intent,
   HTTP success describes transport, and only the validated matching receipt permits ACK
   (`HubDurableOutbox.acknowledge`). (c) Run `testOriginalReceiptMismatchRetainsAndValidACKPersistsBinding`.
   (d) Neither a successful build nor an attempt log establishes server receipt.
3. **4/4** — (a) While `HubRawStream.flush` awaits admission, a second call can take
   the same prefix and remove it twice. (b) Assert one admission at a time per route and
   exactly [0, 1, 2, 3, 4, 5] in order. (c) Append 5 during the first admission as in
   `testOverlappingFlushesDeliverEveryItemOnceInOrder`. (d) Inspect device crash reports
   over time separately. This test gives no uptime guarantee.
4. **4/4** — (a) Honor the stored OFF even when a late start reports success
   (`testAStartFinishingAfterAnOffDoesNotHideThatOff`). (b) End the wait and reject
   stale resumes after the barrier (`testAnOwnerStopEndsTheWait`,
   `testInvalidatedResumeAfterBarrierDoesNotRestart`). (c) Keep other streams running
   under their own switches. (d) Simulator tests establish these decisions. Confirm the
   engine stop and absence of a new start before ON in device logs.
