# Hub producer adoption

This document describes the producer foundation and opt-in runtime integration,
not a completed migration. No device provisioning or natural route acceptance
is established by this document. Legacy delivery remains enabled until each
route has consumer acceptance and an explicit cutover configuration.

## Storage contract

The Hub-owned `recall-producer-v1` profile is the wire authority. New observations
use source `recall` and external ID
`v1:<route>:<base64url(device_id)>:<base64url(observation_id)>`, without padding,
case folding, or Unicode normalization. The complete ID is limited to 512 ASCII
characters. An observation's original bytes, source payload, and full encoded
envelope are fixed before its first attempt and reused unchanged on retries.
Owner ruling (2026-10-31): recall sends everything it reads, without thinning, and Hub is the only
path consumers read. Readings go in batch events of up to 2000 items, on their own lane
(`metadata-raw`), each `{deleted: [], items: []}`:
`recall.gps-track.v1` (domain gps, every fix past the accuracy filter),
`recall.health-samples.v1` (domain health, HealthKit samples and opt-in direct-ring records; `deleted` lists removed HealthKit uuids),
`recall.motion-activity.v1` (domain health, activity readings, step updates and step events),
`recall.battery-level.v1` (domain status). They follow the provisioned route of their stream.
Health samples measured before the first run minus 14 days are held back until the owner decides Hub
retention (Hub keeps health 30 days from receipt). Owner ruling (same day): data that adds nothing is not sent. A rewrite with the same content is withheld,
`deleted` lists only samples Hub received with no copy left, and an unchanged motion reading is
skipped (`HealthSampleLedger`, kept on disk one row per entry). A resent batch may repeat: readers dedupe by `uuid` and apply `deleted`. Items waiting for a flush (up to 2 s) are
in memory and die with the process. The live GPS, Health snapshot and status routes are unchanged.

Direct-ring records use a separate protected archive and the discriminated item
type `smart_ring.hrv_history`, with SDK-labelled raw values under `ring` instead
of a standard quantity `value`/`unit`. They do not modify HealthKit samples or
summaries. Their frozen batches use `time_basis: ring_captured_at`, retain stable
bodies/identities across restarts, and remain pending until durable outbox admission.
The existing health-samples provisioning and metadata-raw lane are reused; reader
acceptance of the new item variant must be verified before enabling it on a device.
See [smart-ring.md](smart-ring.md) for source separation, retention holds and limitations.

Fix identity and GPS delivery identity are different. Health snapshots do not
imply collection of all raw HealthKit samples. Each snapshot may carry two optional
fields, always the whole last 14 days, so entries repeat across snapshots and may change:
`sleepSessions[]` = `{start, end, totalMinutes, remMinutes, deepMinutes, coreMinutes, awakeMinutes,
source, sourceBundleId, sampleCount}` (identity: `start` + `sourceBundleId`; the newer snapshot wins)
and `heartRateDays[]` = `{day, timeZone, avg, min, max}` (identity: `day` + `timeZone`). See
[healthkit.md](healthkit.md). Reaction settings are commands,
not archival observation fields.

The complete UTF-8 JSON request, including base64 originals, must fit 20,971,520
bytes. Oversize, conflict, timeout, or any failed receipt check does not authorize
deletion. Chunked upload is not implemented in this client foundation.

Only HTTP 201/200 with a matching storage receipt establishes Hub storage.
Validate version, source, external ID, original hash and byte length, canonical
event UUID, and positive ingest sequence. Bind the first event ID durably and
require the same binding on later receipts. A metadata-only receipt cannot
acknowledge an original. Storage is not ASR completion or notification delivery.

`HubIngressTransport` accepts an explicitly provisioned HTTPS endpoint and
source credential. It does not borrow Gateway credentials, follow redirects,
dispatch work, or log bodies. Transport errors leave recovery to the durable
outbox. Endpoint configuration alone does not prove tailnet-only deployment.

`HubDurableOutbox` stores immutable envelopes in SQLite with `synchronous=FULL`.
Admission checks and insert, lease selection and update, and receipt validation
and body release each execute in a transaction. Expired leases recover the same
bytes after restart. Same-ID/body admission is idempotent; a content change
conflicts even after ACK, using a retained body fingerprint. ACK expectations
and previous event bindings come from the durable row, never caller overrides.
The queue reserves a bounded receipt slot when accepting each pending item.
GPS leasing alternates the newest `occurred_at` with historical FIFO, beginning
with the newest source clock after process start. This keeps live location from
waiting behind a disconnected backlog while historical observations still drain.
All other lanes keep FIFO. Ordering never changes a payload, source clock, ID,
receipt expectation, active lease, or retention requirement; nothing is evicted.
GPS receipt records are automatically reclaimed under capacity pressure once neither
the source queue nor a pending legacy batch owns the observation (see capacity
recovery below). Other routes retain their receipt tombstones. Reaching a lane's
limit rejects new admissions without preventing ACK of already accepted items.

The GPS source queue preserves Date's original binary64 reference clock in the additive
`sourceReferenceSeconds` field, marked `timePrecision=reference`. Admission and telemetry use that clock while the
legacy ISO 8601 `timestamp` remains readable by older builds. Older whole-second
and millisecond queue files still load. For a previously
acknowledged GPS row from the millisecond queue only, a rounded whole-second boundary
may be reconciled against the prior-second `source_payload.timestamp`. The complete
candidate must reproduce the stored body fingerprint, with identity, `occurred_at`
and all other bytes unchanged. This is not new admission, a changed receipt, or
permission to retire an unacknowledged row. New lossless-clock rows never use this
compatibility check. Already dual-acknowledged source rows release their queue
reservation individually, without waiting for neighbouring deliveries; the Hub
identity/receipt ledger remains retained and all lane budgets remain unchanged.
The new clock uses `timeIntervalSinceReferenceDate` without a Unix-epoch conversion:
the epoch addition can itself round a Date across a whole-second payload boundary.

### Request bytes versus Hub read representation

The producer wrapper uses Foundation `JSONSerialization` with sorted keys, while
`source_payload` is inserted from its validated original UTF-8 object bytes.
This preserves that input's numeric literals locally; it does not define a
cross-language canonical JSON format. The complete encoded request is stored as
a SQLite BLOB, returned unchanged by leasing, and assigned directly to HTTP
body on retry. Rebuilding the envelope on retry is not the supported path.
The opt-in audio adapter freezes persisted chunk fields and explicit unknown
capture evidence. It excludes mutable reaction/language commands and current
location/timezone from archival audio observations. Legacy multipart numeric
fields remain strings; the archive does not silently convert their types.

Three hashes have different meanings: the outbox body fingerprint covers complete
POST bytes, the original SHA-256 covers blob bytes, and the Hub content hash is
Hub-owned canonical event identity/content checking. They are not interchangeable.

Code inspection at Hub `d28455e` found HTTP JSON parsing (`hub/http.py:141`),
canonical parsed-metadata serialization (`hub/store.py:128-130`), and metadata
parsing/reserialization on read (`hub/store.py:301`, `hub/__main__.py:153,177`).
Consequently, MCP read does not promise the producer's original JSON bytes or
number spelling. Saving an inbox's received representation is not proof of
original-request byte equality. Downstream comparisons must use the Hub-owned
read/content contract, not a guessed reconstruction of producer bytes or a
separately implemented Hub canonicalizer.

The resolved authority is the Hub's `docs/contracts/event-content.md` (owner
release `c290e23`). `get_event` exposes stored `content_sha256` with
`content_hash_scheme="hub-event-v1"` on both complete and paginated metadata.
An inbox binds `(source, external_id)` to event ID, scheme, content fingerprint,
and blob hash; subsequent differences conflict. Require matching event identity
and fingerprint on every page and complete metadata reassembly before admission.
Missing or unsupported schemes are unmet admission, not a local hash-generation
fallback. List summaries and storage receipt v1 are unchanged; producer receipt
validation therefore needs no change. These values add no blob permissions,
signature guarantee, or evidence of processing completion.

For binary64 consumers the portable integer range is `[-(2^53-1), 2^53-1]`.
Floats have binary64 precision, not arbitrary-precision decimal fidelity:
`0.10000000000000001` can collapse to `0.1`, while integer `1` and float `1.0`
can have different Hub fingerprints. New nonfinite writes are rejected; that
does not certify or rewrite historical rows. A route requiring exact decimals,
larger integers, or original UTF-8 needs an explicit owner-agreed representation
before admission, with no automatic string conversion or raw-JSON reconstruction.
Original byte length comes from a validated receipt or authorized original bytes,
never from interpreting the event-content fingerprint.

## Capacity and activation boundaries

Channel report source clocks accept both the reporter's whole-second ISO8601
format and fractional timestamps in retained payloads. This parsing repair does
not change report cadence, collection scope, or legacy cutover state.

Each existing telemetry delivery captures now-playing once and passes that
snapshot unchanged to Hub admission and the legacy immediate/background attempts.
Background Health-only delivery also archives its already-collected attachment.
Legacy construction rechecks the media toggle and route-specific cutover flag;
stopping legacy now-playing does not strip GPS/Health or suppress Hub admission.
No new observer or collection cadence is introduced.

For Hub-enabled glasses handoffs, whole-second and fractional capture timestamps
are accepted. Invalid capture timestamps retain the committed image/sidecar pair
and record `invalid_capture_clock`; they are not replaced by import/current time.
Such pairs are explicitly unadmitted, not proof of complete glasses coverage.

Approved independent limits are GPS 128 MiB, Health aggregate snapshots 64 MiB,
raw batches 512 MiB, status 32 MiB, glasses 512 MiB and control 16 MiB. Audio retains the existing
`storageCapMB` setting. Outbox bodies use their actual encoded byte length;
a row that is not yet acknowledged reserves its body plus 4096 bytes, so its ACK never needs an unreserved
slot; once acknowledged, only the identity/receipt ledger remains and it is counted at its real byte size plus
128, never above 4096 (`HubDurableOutbox.retainedCostSQL`). Counting every acknowledged row a full page
filled the 32 MiB GPS lane at about 8,192 rows (2026-10-11) and rejected all new positions. No receipt or
identity is removed; this is lane byte accounting, not a free-disk guarantee.

Admission and the usage report read per-lane totals instead of summing the table: four full passes per
admission and 28 per report had become the main background disk load at 257,000 retained rows (2026-12-23).
The totals are counted once per process and then kept by triggers in the transaction that changes the row,
so a refused admission rolls both back. They are temporary to the connection: the file keeps its schema, and
a write by another connection (`PRAGMA data_version`) makes them be counted again. The admission rules and
limits are the same. `hub_outbox_pending_v1` indexes only rows still owed to the Hub, so a lease does not walk
past every receipt; it is built once, on the first lease, and leasing works without it. A new query on
`hub_outbox_v1` must not scan the table on a recurring path.
A queued GPS sample is released by content, not by identity: its stored envelope hash must equal
the envelope it produces now (`HubProducerContract.matchesStoredEnvelope`). The exact envelope is
tried first. Only a sample persisted by a queue file that stored whole seconds (`timePrecision` is
nil) whose time has no fractional part is also tried with the 999 other millisecond values of
`occurred_at`, because those milliseconds are gone for good; a sample recorded with milliseconds is
never searched, and a different millisecond there is a different observation. The queue file now
writes fractional seconds and still reads whole-second files.

Diagnostics are body-free and bounded: per lane the channel status carries pending /
acknowledged / reserved counts and bytes, the cap, the newest receipt time written by this
build, and the last specific refusal (`admission_lane_full`, `admission_ledger_full`,
`admission_conflict`, `admission_invalid`, `admission_persistence`). A lane crossing 80% of its
budget records one `usage_ge_80` gap, and one `usage_recovered` below 70%. When the outbox cannot
be read the state is `unknown`, never healthy. The channel status, and with it this capacity
diagnostic, is sent at least once an hour even when everything is normal (the first tick sends when no
acknowledged-level time is stored, otherwise within an hour of the last acknowledged one), so the server can tell a quiet healthy device from one that stopped reporting.
GPS capacity recovery runs before positive producer reservations and in the GPS
delivery worker, independently of connectivity, transport configuration, or UI
authentication. At 70% usage it collects the oldest retired GPS receipt records
until usage is at most 50%, or no eligible records remain; checks are coalesced
to once per 30 seconds. The collection snapshots acknowledged candidates before
reading source-queue and pending legacy-batch ownership, then deletes only those
snapshot candidates in one transaction. A later ACK cannot be collected using an
older ownership snapshot. Source samples, source delivery markers, pending legacy
batches, active foreground GPS receipt claims, unacknowledged bodies, and non-GPS
lanes remain protected. Claims are checked inside the outbox actor's deletion
transaction, including claims started after candidate selection. Unreadable
ownership or an unrecognized observation identity defers collection, not delivery.
The server remains the durable owner of retired observations; this only releases
local receipt/dedup bookkeeping that has no remaining producer owner. A body-free
activity entry records the number reclaimed. GPS source rows with all required
receipts are retired before network gating and before new Hub admissions, so an
offline policy or a blocked neighbour cannot prevent local capacity recovery.
Full lanes still reject new admissions and retain all unACKed items. These logical
limits are not measurements of SQLite page/journal overhead or a guarantee against
physical disk exhaustion.

Transport failure diagnostics retain only the fixed `NSURLErrorDomain` numeric
code and the lease/transport/receipt phase, or an HTTP status. URL strings,
localized descriptions, userInfo, credentials, and response bodies are never
carried into those diagnostics; an unknown error remains a fixed category.

The in-app Hub connection banner uses these natural outcomes, separately from
ordinary offline status. A local network path plus a Hub connection failure
suggests checking Tailscale; it never proves Tailscale is off or the Internet is
reachable. TLS, HTTP access/rejection, and receipt failures have distinct text.
With iOS notification permission, all lanes share one local notification claim
persisted across relaunches. Continued failures and interface changes do not
repeat it. Only a real HTTP response re-arms the connection-outage notification;
this is not receipt validation or GPS delivery acceptance. No diagnostic probe,
credential, or VPN-setting change is added. See
`handoff/011-hub-connection-alert.md` for authorization and stale-request semantics.

Hub-enabled audio reserves 14 MiB for the source CAF, the 20 MiB maximum
encoded envelope, and 4096 bytes for its receipt before creating a writer.
AudioFile write and resize callbacks enforce the 14 MiB physical file limit;
this is not a bitrate/duration estimate. The shared outbox budget accounts for
existing source files, other reservations and retained rows. A process restart
clears only stale capture reservations, never original files or queued rows.
Write/finalize failures retain the partial file, preserve pending samples in
memory and record a gap; they never create a normal uploadable partial original.
Memory samples are not crash-durable. Lane capacity failure rejects new capture
without deleting previous unACKed originals. The legacy writer is unchanged.
The live glasses handoff holds a shared
original-lane gate across source-size accounting, copy and model persistence;
outbox admission holds the same gate across its source snapshot and DB commit.
Glasses admission includes source bytes plus base64 expansion and metadata
headroom before copying. This margin is not a claim that arbitrary metadata or
oversize originals fit the inline envelope. Final outbox admission
still checks the actual serialized envelope size, not an estimated raw limit.

Gap counters are bounded local control records. Failed admission or physical
writes do not produce a receipt. If recording the gap also fails, logs explicitly
say that the gap was not persisted. No lane borrows another lane's capacity.

### Adding an outbox lane

The channel report lists every lane by name in sorted order, and the telemetry
receiver and its Doctor require that exact list. An unannounced new lane makes them
report the capacity diagnostic as `unknown` although the app sent it correctly
(2026-10-31, `metadata-raw`). Tell the receiver's owner before deploying a build
that adds a lane.

## Runtime and provisioning

Health snapshots may include direct-ring measurements in `records`. Direct heart
rate can replace an overlapping HealthKit aggregate as the representative, with
its point-measurement aggregation and original time intact. Optional
`sourceRecords` retains original candidates and must not be added to `records`.
Raw HRV/stress remain namespaced quantities, not HealthKit SDNN. Direct candidates
carry `sourceObservationID` and pseudonymous `sourceDeviceID`. Ring-originated
snapshots use the existing health-snapshot route even with HealthKit OFF, without
including cached HealthKit data. See [smart-ring.md](smart-ring.md).

`HubProvisioning` imports a private device-bound configuration into a dedicated
Keychain item in AppDelegate, before background producer observers start. The configuration contains only Recall's
source token, independent HTTPS endpoint, device identity, enabled routes and
per-route legacy-disable latches. It never copies the Hub's full source policy
or borrows Gateway authentication. A missing/unreadable credential does not
clear previously activated route latches or restore disabled legacy delivery.

`scripts/provision-hub.py --config <private-file> --device <device>` stages the
mode-600 configuration without printing its contents. The app removes the import
file only after exact Keychain read-back. Staging alone is not proof of import,
authenticated transport, or route acceptance. Source-specific provisioning by
the operator remains required; endpoint/token values never belong in this repo.

The Hub source-only exporter schema is `{schema_version, source, base_url,
bearer_token, allowed_domains}`. Convert it explicitly to the device schema;
never treat domain allowance as permission to activate every route or stop legacy
delivery. Offline conversion uses `--source-export <private-export> --device-id
<bound-id> --enable-route <route> --output <new-private-file>`. No route is enabled
by default; each selected route must have an exact allowed domain. The output is
created exclusively with mode 0600, refuses existing files and symlinks, and always
sets `legacyDisabledRoutes` to an empty list. Conversion does not contact a device. The owner has announced source-export placement; its Recall-only profile was
privately retrieved and validated. This is not device Keychain enrollment.
Do not enable audio release from a source-code commit.
The Hub owner has confirmed production reflection; authenticated operator
capabilities match processing receipt v1 and `local-stt-v1`. Device receipt and
route evidence remain separate requirements.

`HubDeliveryService` runs independently leased lanes at startup and retries
persisted request bytes. Original upload managers keep legacy delivery success
separate from Hub receipts. Expired audio may be stored, but never restarts a
legacy reaction after the existing ten-minute processing deadline. Restart
cleanup deletes only files whose durable model state already establishes ACK
and completed release, not merely a successful HTTP response.

The selected audio contract is Hub `audio-platform-completion.md` and
`stt-jobs.md`: Hub owns local STT for every admitted original. Device release
requires both matching original storage receipt v1 and a durable processing
intent receipt. The immutable job/original/pipeline binding is stored atomically
with local ACK; mutable job state is not ASR success. This supersedes historical
A/B alternatives; there is no outstanding user A/B or capacity question.
Capture end remains unknown. `startedAt + duration`, DB creation, upload time,
and Hub receive time cannot substitute for an actual capture end.

## Remaining acceptance

- Complete and prove original capture staging reservations before audio activation.
- Import Recall-only private configuration and verify its device Keychain receipt.
- Prove each route using natural producer ID -> verified Hub receipts -> scoped
  MCP read -> required consumer correlation, without publishing personal values.
- Verify Hub job binding/recovery and preserve capture uncertainty in consumers.
- Stop each old delivery only after its consumer owner's synchronized GO.

No runtime route is accepted by compilation or unit tests alone. Retention,
collection consent, visible UI, and foreground/read-state behavior are unchanged.

## First device integration evidence

A signed device build was installed and launched without foreground activation.
The authoritative device log confirmed private Keychain import. Non-audio routes
were configured (GPS, Health aggregates, geofence, Wi-Fi, channel reports,
now-playing and glasses); audio activation and all legacy-stop flags remain off.
The first natural device snapshot contained verified durable storage receipts
for two GPS deliveries, one Health snapshot and one Wi-Fi observation. This is
producer receipt evidence, not proof for missing routes or consumer cutover.
The Hub owner received a correlation request for scoped MCP/consumer checks;
message queue acceptance is not proof that the owner completed those checks.
