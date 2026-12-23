import Foundation

final class RecordingStateManager {
    static let shared = RecordingStateManager()

    static let appGroupID = "group.com.example.recall"
    static let darwinNotificationName = "com.example.recall.recordingStateChanged"

    private let isRecordingKey = "isRecording"
    private let userStopIntentKey = "userStopIntent"
    private let defaults: UserDefaults

    private init() {
        defaults = UserDefaults(suiteName: Self.appGroupID) ?? .standard
    }

    /// What Control Center shows. Writing it asks nobody to act: only `applyExternalToggle`
    /// notifies the app.
    var isRecording: Bool {
        get { defaults.bool(forKey: isRecordingKey) }
        set {
            defaults.set(newValue, forKey: isRecordingKey)
            defaults.synchronize()
        }
    }

    /// The owner's switch: true from an OFF until the next ON. Only the owner's ON and OFF write
    /// it (the Audio toggle in the app, and `applyExternalToggle`); everything automatic reads it.
    /// It is intentionally separate from AudioRecordingEngine.userStopped, which is an in-memory
    /// watchdog guard.
    var userStopIntent: Bool {
        get { defaults.bool(forKey: userStopIntentKey) }
        set {
            defaults.set(newValue, forKey: userStopIntentKey)
            defaults.synchronize()
        }
    }

    /// What the owner asked for last. One stored value decides: with two, the app could read a
    /// switch half written by Control Center, or its own report of the engine, as a command.
    var wantsRecording: Bool { !userStopIntent }

    /// Control Center / App Intents switch. An OFF is saved as the durable stop intent in the
    /// same step, because the app process may not exist yet to apply it: a later launch,
    /// retry or pending start must still find the owner's stop. An ON clears it the same way,
    /// because opening the app no longer does.
    func applyExternalToggle(_ on: Bool) {
        userStopIntent = !on
        isRecording = on
        postDarwinNotification()
    }

    private func postDarwinNotification() {
        let name = CFNotificationName(Self.darwinNotificationName as CFString)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, name, nil, nil, true)
    }

    func observeDarwinNotification(callback: @escaping () -> Void) -> DarwinNotificationToken {
        DarwinNotificationToken(name: Self.darwinNotificationName, callback: callback)
    }
}

final class DarwinNotificationToken {
    private let name: String
    private var callback: (() -> Void)?

    init(name: String, callback: @escaping () -> Void) {
        self.name = name
        self.callback = callback

        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { (_, observer, _, _, _) in
                guard let observer else { return }
                let token = Unmanaged<DarwinNotificationToken>.fromOpaque(observer).takeUnretainedValue()
                token.callback?()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterRemoveObserver(center, observer, CFNotificationName(name as CFString), nil)
    }
}
