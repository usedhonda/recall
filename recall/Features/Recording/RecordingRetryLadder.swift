import Foundation

/// Paces the attempts to start recording once it has failed to start. The waits grow to
/// 30 minutes, because in the background iOS refuses nearly every attempt. Opening the app
/// is the moment iOS grants the microphone, so it ends the wait and starts the ladder over.
@MainActor
final class RecordingRetryLadder {
    /// Seconds before each attempt; the last one repeats. There is no cap on attempts, only a
    /// sparser cadence, so a long refusal costs little battery.
    static let seconds = [10, 30, 60, 120, 300, 900, 1800]

    private let sleep: @Sendable (Int) async -> Void
    private var waitsTaken = 0
    /// Attempts in a row that iOS refused outright; those wait longer than other failures.
    private(set) var refusals = 0
    private var attemptNow = false
    private var waiting: Task<Void, Never>?

    init(sleep: @escaping @Sendable (Int) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.sleep = sleep
    }

    /// Returns when the next attempt is due, with the seconds it was scheduled for: 0 when the
    /// app was opened during the attempt before. Cancelling the calling task ends the wait.
    func waitForNextAttempt() async -> Int {
        guard !attemptNow else {
            attemptNow = false
            return 0
        }
        let step = refusals > 0 ? refusals + 1 : waitsTaken
        let delay = Self.seconds[min(step, Self.seconds.count - 1)]
        waitsTaken += 1
        let sleeping = Task { [sleep] in await sleep(delay) }
        waiting = sleeping
        await withTaskCancellationHandler { await sleeping.value } onCancel: { sleeping.cancel() }
        waiting = nil
        return delay
    }

    func noteFailure(refused: Bool) {
        refusals = refused ? refusals + 1 : 0
    }

    /// The app came to the front. A wait in progress ends now; an attempt in progress is
    /// followed by another one at once, because it may have begun while still refused.
    func appOpened() {
        waitsTaken = 0
        refusals = 0
        if let waiting {
            waiting.cancel()
        } else {
            attemptNow = true
        }
    }
}
