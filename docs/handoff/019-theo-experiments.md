# Recall experiments and decisions, 2026-12-26

Base b49b293. Rank determines the order of work. Require a measured result or
a reason to decline each intervention. No changes to runtime, build settings,
services, open branches or devices. Run scripts from the repository root
after `mkdir -p .local`. The simulator used an empty local YAML overlay.
The initial safe-xcodebuild wrapper omitted git-lfs from PATH and checkout
failed. Normal xcodebuild resolved the pinned packages with hooks intact.

## 05 and 01 — Measure before choosing a prototype

Repeated #22 at 03d12df using its unmodified RuntimeLoadProbe and the
workload in that revision’s handoff 018. Removed the temporary probe and
regenerated the project afterwards. One Debug iPhone 15 iOS 17.5 simulator
run. Wall and process CPU in ms, endpoint RSS in MiB, charged writes and
net fixture growth in KiB. Startup includes XCTest. Stop closes capture
admission and reads the tail. Stopped is a second quiet period, not process exit.

| Work | Wall | CPU | RSS | Writes | Growth |
|---|---:|---:|---:|---:|---:|
| startup | 2709.402 | 2036.073 | 281.250 | 4.000 | 0.000 |
| open | 6.256 | 10.822 | 281.703 | 132.000 | 28.000 |
| idle | 5007.143 | 49.297 | 283.172 | 0.000 | 0.000 |
| audio-original | 353.789 | 296.092 | 304.875 | 14944.000 | 8608.000 |
| gps-delivery | 187.131 | 163.694 | 305.750 | 7760.000 | 52.000 |
| health-snapshot | 165.194 | 149.458 | 306.656 | 7688.000 | 52.000 |
| glasses-original | 292.124 | 261.215 | 327.172 | 16940.000 | 8608.000 |
| now-playing | 158.866 | 139.487 | 328.062 | 8176.000 | 48.000 |
| ring-60 | 12.044 | 11.036 | 328.922 | 96.000 | 48.000 |
| ring-0 | 0.115 | 0.129 | 328.938 | 0.000 | 0.000 |
| reopen | 0.861 | 0.744 | 328.953 | 0.000 | 0.000 |
| recover-gps-delivery | 306.711 | 259.557 | 330.953 | 16064.000 | 16.000 |
| recover-health-snapshot | 331.456 | 290.778 | 332.766 | 16028.000 | 0.000 |
| capture | 8.696 | 8.379 | 332.953 | 0.000 | 0.000 |
| stop-read | 2.768 | 2.503 | 332.953 | 0.000 | 0.000 |
| stopped | 5029.405 | 24.929 | 326.719 | 0.000 | 0.000 |

Feature inventory and priorities:

1. GPS and Health recovery each leased and acknowledged 100 records.
   GPS charged 16,064 KiB against 16 KiB growth. Health has similar writes
   without GPS ordering. Test transaction overhead first.
2. Audio and Glasses admitted 100 originals each (64 KiB each). Profile
   encoding next. Both have much larger bodies than the 100 Media updates.
3. Ring replay added no rows or writes. Capture wrote 300 blocks of 512
   floats. Defer changes to these paths. The probe excludes sensors, real
   network, VAD, final encoding, phone power, OS termination and long uptime.

Run `python3 scripts/theo/transactions.py`. HubDurableOutbox uses FULL sync
and BEGIN IMMEDIATE. Model only the body-to-receipt transition on 100 leased
rows of 320 bytes each. Rotate order over six fresh databases per variant.
Require rollback to retain all bodies and reopen to yield every matching
receipt. Median milliseconds on this Mac for widths 1 / 10 / 100 were
85.891 / 8.586 / 1.113 (1 / 10.00 / 77.18 times). Only width 100 clearly
exceeds the 10x target. Do not ship batching on this evidence. It assumes
already validated receipts ready together, omits lease and validation work,
and does not test crash replay, arrival latency or fairness between lanes.

## 03 and 04 — Project history and time

Git already retains reviewed work. Running
`python3 scripts/theo/history.py search --term vibeterm --before 2026-06-26`
found 2cdc5b7 and ab58c68 from April 30, over six months old. Search covers
added and removed lines in handoffs and Codex work notes. Use git show on
the returned revision. The current T3 list only reached December 23.
Do not infer six months of conversation retention from Git.

For local reviewed notes, pipe JSONL to `python3 scripts/theo/history.py import`.
Example row (synthetic):

    {"ref":"example-1","day":"2026-12-01","note":"Check queue replay","queue_ms":30,"run_ms":800}

Use a stable unique reference per run. Repeated references are ignored.
Search returns references, not message bodies. Keep the ignored SQLite file
local. Imported a minimized timing snapshot and confirmed a backlog note
was retrievable. No raw conversations or run identifiers committed.

`python3 scripts/theo/history.py stats` over 15 completed runs from the ten
prior listed project threads (Dec 23–26, T3 recentRuns) gave 7,313 ms total
queue time, median 383 ms, max 1,405 ms (startedAt minus requestedAt).
Execution totaled 12,464,282 ms, median 193,106 ms (completedAt minus
startedAt). Parallel runs overlap. Execution includes model work and is
not user wait time. No queue optimization warranted in this sample.

Shared service work remains: retain access-controlled searchable messages
and run links across worktree deletion for at least six months, support
deletion and verify retrieval against a dated message. Export stable IDs
and timestamps for tool, approval and model waits. Union overlapping
intervals per run before attributing blocked time. No global settings changed.

## 06 — Independent on-device responses

Run `swift scripts/theo/Packets.swift` on macOS 27 with Foundation Models
available. Six fixed binary questions keyed to stream-independence.md
lines 19–40. Greedy generation, 18 fresh sessions, no tools, no answer key
in prompts. Score trimmed uppercase exact match. Sum model tokenCount on
each completed transcript including prompt and answer. No billing estimate.

| Input | Answers in script order | Correct | Total tokens |
|---|---|---:|---:|
| Key | N Y Y N Y N | | |
| Entire contract | N N N N Y N | 4/6 | 8845 |
| Summary | N N N N N N | 3/6 | 415 |
| Indexed excerpts | N N N N Y N | 4/6 | 803 |

The index uses preselected sections, so retrieval has no model calls and
selection errors are unmeasured. Equal scores with 91% fewer tokens favor
excerpts for these questions. Both missed silent Health startup and queue
drain. Do not replace executable checks or generalize to other models.

## 07 and 08 — Reconciliation before opening this PR

Three issues and six draft PRs. Compared descriptions and changes against
main and #22's prior audit. No edits to their files or tracker state.

| Item | Decision and outstanding evidence |
|---|---|
| #8 | Resolved in source. TelemetryUploader checks Hub IDs and legacy delivery. Missing-task ledger test retains the body. Still verify relaunch and receiver IDs on hardware. |
| #9 | Resolved in bundled handler. persistHealth2State awaits persistence. Seven handler and persistence tests passed. Installed receiver unknown. |
| #10 | Resolved in source. AudioLifecycleOwnershipTests covers late admission, detached finish and stop generation. Interrupted phone chunk still needs a trace. |
| #11 3b7d9df | Conflicting duplicate of stop work. Compare fixture-only assertions before retirement. Avoid engine and contract edits. |
| #15 41d9406 | Applicable. Three MWDAT products but no tracked Swift references. Verify implicit initialization and Glasses handoff before removing. |
| #16 332aec6 | Applicable. Lock still at SwiftNIO 2.97.1, draft proposes floor 2.101.1. Resolve together with #15 because both touch build inputs. |
| #20 88f6216 | Applicable. dequeueAll deletes before retry confirmation. Verify termination and duplicate ACKs. Avoid extension changes. |
| #21 0fa34e1 | Complementary. Stream shutdown races and rubric absent on main. Preserve manager seams and separate tests there. |
| #22 03d12df | Reused measurements framework, superseded manual coverage with response scoring here. Keep the probe and 018 on that branch. |

Prioritize #20 for data loss, #16 for dependency maintenance, #15 for
unreferenced linkage. Additional removal candidate: RingBuffer.read(lastSeconds:sampleRate:)
has only its declaration in tracked Swift and reads filled outside the lock.
Keep read(lastSamples:) used by AudioRecordingEngine. No deletion in this
inventory. The four DEBUG sites guard test startup, settings and simulated
Health permissions. Keep them. TelemetryUploader still consults legacyAllowed
per route, so compatibility removal needs a migration decision.

## 09 — Mutation score and regression

Run `python3 scripts/theo/mutations.py`. The temporary Swift package copies
the production RingBuffer and its XCTest file, changing one expression at
a time. Six original tests killed lost skip accounting (0 vs 150) and
wrong oversized-write tail (0 vs 150), but survived setting filled to
capacity on reset. The app calls reset in three engine paths. Added a
wrapped-buffer reset and continuation test. The same mutant now reports
4 vs 0 stored samples. Score moved from 2/3 to 3/3 for this set only.
No production failure was observed. The unchanged implementation passed
all seven ring tests, plus 11 lifecycle and nine ledger tests in the
simulator. No phone install, deployment or live delivery check.

## 10 — No CI optimization to implement

GitHub Actions runs filtered by created=2026-09-26..2026-12-26 returned
total_count 0, workflows 0. No workflow, CircleCI, Jenkins, Bitrise,
ci_scripts or GitLab CI paths changed across local refs in the window.
Check runs and combined status counts were both zero at b2aad34, ee4b69f,
c78a74c and b49b293. Decline wait, duration and cost estimates. Missing
records cannot establish zero spend or exclude unreported external CI.
