# Incident regression and agent evaluation

The incident source is `handoff/017-background-crash-and-recovery.md`. Tests below are
executable evidence for the named behavior, not proof of phone delivery or prolonged operation.

| Incident | Regression coverage | Expected result / remaining gap |
| --- | --- | --- |
| Concurrent raw flush crashed after duplicate removal | `HubRawStreamTests.testOverlappingFlushesDeliverEveryItemOnceInOrder` | Every item delivered once in order; the handoff records reproduction after removing the guard. Long-running phone stability remains separate. |
| Opening after refused recording start did not interrupt retry delay | `RecordingRetryLadderTests.testOpeningTheAppEndsTheWaitAndStartsTheLadderOver`, `testOpeningTheAppDuringAnAttemptIsNotLost` | Opening interrupts the wait, including during an attempt. Real device audio recovery requires device observation. |
| Location OFF retained position and accepted late fixes | `LocationOffTests.testSwitchingOffForgetsThePositionAndIgnoresALateFix` | Stored position clears and late fix is ignored. The handoff records failure when clearing is removed. |
| OFF raced with audio start / Control Center | `DurableOffAndChannelAckTests.testAStartFinishingAfterAnOffDoesNotHideThatOff`, `testAStartThatFindsAnOffStoredCarriesItOut` | Owner's OFF remains authoritative even across start. Device interruption timing is separately verified. |
| Independent stream blocked by another | `HubRawStreamTests.testABusyRouteDoesNotHoldBackAnotherRoute`, `HubDurableOutboxTests.testFullLaneDoesNotConsumeOtherLaneAndReservesReceiptSlots` | A busy or full lane does not block another. These do not establish every top-screen toggle's runtime independence. |
| Data removed before receipt or wrong receipt accepted | `HubDurableOutboxTests.testReopenedLeasePreservesBytesAndNeverDrainsBeforeACK`, `testOriginalReceiptMismatchRetainsAndValidACKPersistsBinding` | Reopening preserves pending bytes; mismatched receipt retains them. Server delivery still requires server-side evidence. |
| Old recording work crosses stop/restart | `AudioLifecycleOwnershipTests.testCancelledResumeAfterBarrierDoesNotRestart`, `testAcceptedTailIsDrainedOnceAndOldTapCannotWriteAfterRestart` | Old work cannot restart or write into the replacement; accepted tail drains once. |
| Location or Health OFF races with send | No direct test identified in this mapping | A send not yet started must recheck its own switch; add deterministic integration coverage. Region events have the explicit exception in the handoff. |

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

The evaluation prompts have not been administered or calibrated against model responses.
