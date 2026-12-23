import Foundation

/// When the recording lane may touch the audio session to get the microphone back, and when
/// it must keep its hands off.
///
/// iOS lets an app in the background go on recording, or pick recording up again after an
/// interruption that iOS itself ends. It does not let one start recording from cold. Device
/// logs from 2026-10-09 to 2026-12-23: every activation the app forced on its own in the
/// background was refused (more than 900 attempts), while an interruption left alone resumed
/// at the first attempt as soon as iOS reported its end, once after 67 minutes. So in the
/// background tearing down a running engine, or re-activating the session in the middle of an
/// interruption, throws recording away until the owner opens the app.
enum AudioRecoveryPolicy {

    // MARK: - A running engine that delivers only zeros

    enum MutedInputAction: Equatable { case none, hold, restart }

    /// Watchdog cycles (10 s each) of exact silence before it counts as a muted input.
    static let mutedCyclesBeforeAction = 3

    /// iOS mutes our input while another app uses the microphone, and unmutes it afterwards.
    /// Only in the foreground can a restart succeed; in the background the engine is held.
    static func mutedInput(silentCycles: Int, appActive: Bool) -> MutedInputAction {
        guard silentCycles >= mutedCyclesBeforeAction else { return .none }
        return appActive ? .restart : .hold
    }

    // MARK: - A paused engine

    enum PausedAction: Equatable {
        /// Leave the session alone, the silent keep-alive player included: whenever it was
        /// played during an interruption, the "ended" notice never came.
        case waitForInterruptionEnd
        case retryBlocked
        case forceResume
    }

    /// - Parameter interruptionOpen: iOS reported an interruption and has not reported its end.
    static func paused(interruptionOpen: Bool, appActive: Bool, activationBlocked: Bool) -> PausedAction {
        if interruptionOpen && !appActive { return .waitForInterruptionEnd }
        return activationBlocked ? .retryBlocked : .forceResume
    }

    /// An "ended" notice is not guaranteed. Past this the wait is reported to the server as a
    /// stop of its own instead of an interruption in progress.
    static let interruptionOverdueAfter: TimeInterval = 600

    static func isInterruptionOverdue(since began: Date?, now: Date) -> Bool {
        guard let began else { return false }
        return now.timeIntervalSince(began) >= interruptionOverdueAfter
    }

    // MARK: - The app comes to the front

    enum ForegroundAction: Equatable { case none, retryBlocked, resumeInterrupted, restartMuted }

    /// Everything the background had to leave alone is settled here, at once: the owner may
    /// only glance at the app, for less than one watchdog cycle.
    static func foreground(
        paused: Bool, activationBlocked: Bool, interruptionOpen: Bool, inputMuted: Bool
    ) -> ForegroundAction {
        if paused {
            if activationBlocked { return .retryBlocked }
            return interruptionOpen ? .resumeInterrupted : .none
        }
        return inputMuted ? .restartMuted : .none
    }
}
