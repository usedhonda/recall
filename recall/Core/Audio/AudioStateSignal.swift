import Foundation

/// What the server is told about the microphone, so that recording which stopped against
/// the owner's wishes is visible instead of looking like a quiet day.
///
/// On 2026-09-17 three stretches were found where recording was off and nobody could see
/// it: another app held the audio session for two hours, and the server could not tell
/// any of it from silence. Agreed with oc-general the same day: the server alarms when a
/// `blocked:*` or `stopped:internal` state has lasted 10 minutes. `stopped:user` is
/// information only — the owner switches recording off on purpose, for battery among other
/// reasons, and an alarm there would just be nagging.
enum AudioStateSignal {
    enum Engine {
        case none, idle, listening, recording, paused
    }

    /// Survives engine recreation and app restarts, so "when did recording last capture
    /// anything" has an answer even straight after a relaunch.
    static let lastChunkKey = "audioState.lastChunkAt"

    /// Whether the owner's audio switch is on. A stop the owner asked for always wins. The shared
    /// `isRecording` flag is only a mirror, written when a start completes or a stop happens; on
    /// 2026-10-14 it read false for hours while the engine was listening and writing chunks, and
    /// the server was told `stopped:user`. A live engine means the switch was honoured.
    static func toggleOn(isRecordingFlag: Bool, ownerStopped: Bool, engine: Engine) -> Bool {
        if ownerStopped { return false }
        switch engine {
        case .listening, .recording, .paused: return true
        case .none, .idle: return isRecordingFlag
        }
    }

    /// - Parameters:
    ///   - toggleOn: the owner's own switch for the audio stream. Off means off by choice,
    ///     whatever the engine is doing.
    ///   - engine: the engine's state, or `.none` if none exists.
    ///   - blockReason: why iOS is refusing to hand the audio session back, nil when it is not.
    ///   - inputMuted: the engine runs but iOS has been delivering only zeros. Nothing is being
    ///     captured, so it must not read as listening.
    ///   - interruptionOverdue: iOS never reported the end of the interruption. The server does
    ///     not alarm on `blocked:interrupted`, so a wait that long needs its own name.
    static func describe(
        toggleOn: Bool, engine: Engine, blockReason: String?,
        inputMuted: Bool = false, interruptionOverdue: Bool = false
    ) -> String {
        guard toggleOn else { return "stopped:user" }
        switch engine {
        case .none, .idle:
            return "stopped:internal"
        case .paused:
            // Paused means iOS took the session. Once a resume has been refused the reason
            // is known; before that it is still an interruption in progress (a call, Siri).
            return "blocked:" + (blockReason ?? (interruptionOverdue ? "interruptionNotEnded" : "interrupted"))
        case .listening:
            return inputMuted ? "blocked:inputMuted" : "listening"
        case .recording:
            return inputMuted ? "blocked:inputMuted" : "recording"
        }
    }

    /// Listening and recording trade places with every sentence. Only a change in whether
    /// audio is being captured at all is worth a message to the server.
    static func healthClass(of state: String) -> String {
        state == "listening" || state == "recording" ? "capturing" : state
    }
}
