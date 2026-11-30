import Foundation

/// Synchronizes pasteboards across connected devices.
/// Device copies must be forwarded explicitly: both native transports ignore host writes
/// that originated from another device.
@MainActor
package final class PasteboardSync {
    private let preferences: any PreferenceStore
    /// The connected devices, which the host's windows own.
    private let sessions: () -> [DeviceSession]
    /// Whether synchronization is on, saved as `PasteboardAutomaticSync`.
    package private(set) var isOn: Bool
    /// The device whose pasteboard last replaced the Mac's, until the change
    /// is sent to the other devices.
    private var changedSession: DeviceSession?
    private var nextDeviceCopy = 0
    /// Only the latest confirmed device copy may replace the Mac pasteboard.
    private var latestDeviceCopy = 0
    private var automaticWrite: (generation: Int, macEdit: Int)?

    /// Reads the choice saved in `preferences`. Without one, it uses the default
    /// that `HostPreferences.registerDefaults()` registers, which is on, so
    /// defaults must be registered first.
    package init(preferences: any PreferenceStore = HostPreferences.defaults,
         sessions: @escaping () -> [DeviceSession]) {
        self.preferences = preferences
        self.sessions = sessions
        isOn = preferences.bool(forKey: HostPreferences.pasteboardAutomaticSync)
    }

    /// Saves the preference and updates all connections without an immediate transfer.
    package func toggle() {
        isOn.toggle()
        preferences.set(isOn, forKey: HostPreferences.pasteboardAutomaticSync)
        for session in sessions() { session.updatePasteboardSync() }
    }

    /// Reserves arrival order without letting an unconfirmed notification supersede a real copy.
    package func reserveDeviceCopy() -> Int {
        nextDeviceCopy += 1
        return nextDeviceCopy
    }

    package func acceptDeviceCopy(_ number: Int) -> Bool {
        guard number > latestDeviceCopy else { return false }
        latestDeviceCopy = number
        return true
    }

    /// An earlier device may have written the Mac pasteboard while a later notification awaited its reply.
    /// The later copy still wins unless the user made a new Mac copy in between.
    package func macEdit(at generation: Int) -> Int {
        if let automaticWrite, automaticWrite.generation == generation { return automaticWrite.macEdit }
        return generation
    }

    package func recordAutomaticWrite(generation: Int, macEdit: Int) {
        automaticWrite = (generation, macEdit)
    }

    /// Whether this is still the latest confirmed copy.
    package func isLatestDeviceCopy(_ copy: Int) -> Bool { copy == latestDeviceCopy }

    /// Coalesces device-originated copies until the end of the run-loop pass.
    /// Only the latest host pasteboard is forwarded to other devices.
    package func devicePasteboardDidReplaceHost(_ session: DeviceSession) {
        let isScheduled = changedSession != nil
        changedSession = session
        guard !isScheduled else { return }
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.sendChange() }
        }
    }

    private func sendChange() {
        guard let source = changedSession else { return }
        changedSession = nil
        // Simulator.app observes the change only while synchronization is on.
        guard isOn else { return }
        for session in sessions() where session.device.identity != source.device.identity {
            session.sendSynchronizedPasteboard()
        }
    }
}
