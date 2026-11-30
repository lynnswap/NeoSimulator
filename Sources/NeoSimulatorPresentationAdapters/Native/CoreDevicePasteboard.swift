import ABIBridge
import AppKit
import NeoSimulatorDeviceIO
import NeoSimulatorKit

package typealias ApplyDevicePasteboard = @MainActor (_ replace: @MainActor () throws -> Int) throws -> Int?
package typealias DevicePasteboardWrite = @MainActor (_ apply: @escaping ApplyDevicePasteboard) async throws -> Int?
package typealias DevicePasteboardObserver = @MainActor (_ write: @escaping DevicePasteboardWrite,
    _ whenConfirmed: (_ accept: @escaping @MainActor () -> Void) -> Void) -> Void

/// A device pasteboard's transfers with a Mac pasteboard. A transfer replaces the destination with all of the
/// source's items and types.
@MainActor
package protocol PasteboardTransport: AnyObject {
    /// Replaces `pasteboard` with the device's pasteboard and returns `pasteboard`'s resulting change count.
    func read(into pasteboard: NSPasteboard) async throws -> Int
    /// Replaces the device's pasteboard with `pasteboard`'s.
    func send(_ pasteboard: NSPasteboard) async throws
    /// Reports device notifications at arrival. `whenConfirmed` accepts a copy once outstanding sends have ruled out
    /// their own echo.
    /// Each transfer passes its synchronous Mac write to `apply`, which checks that it is still current.
    /// It returns the resulting change count, or nil if replacement was declined.
    func observeDeviceChanges(into pasteboard: NSPasteboard,
                              _ changed: @escaping DevicePasteboardObserver) async throws
    /// Observes `pasteboard`'s later changes until the observation ends or the task is cancelled. For each change that
    /// a device did not write, `changed` receives the transfer that replaces the device's pasteboard with it. A change
    /// that `pasteboard` no longer holds when it is reported, or when its transfer starts, does not transfer.
    func observeChanges(of pasteboard: NSPasteboard,
                        _ changed: @escaping @MainActor (_ send: @escaping @MainActor () async throws -> Void) -> Void) async throws
}

/// Transfers a default-set simulator's pasteboard through CoreDevice, as `devicectl device pasteboard` does.
/// SimPasteboardPlus, which Simulator.app uses, still reads an iOS 27.2 guest's pasteboard, but its sends no longer
/// replace it.
@MainActor
package final class CoreDevicePasteboardTransport: PasteboardTransport {
    package static let feature = "com.apple.coredevice.feature.pasteboard"
    /// The device's general pasteboard, as CoreDevice's pasteboard service names it.
    package static let devicePasteboard = "general"

    private let remote: CoreDeviceRemoteScreenDevice
    private let bindings: Bindings
    /// The device's pasteboard implementation, which the first transfer or observation resolves.
    private var resolvedService: Service?
    private let sends = SendAcknowledgments()

    /// A pasteboard's change, as CoreDevice stamps a snapshot of it. Change counts order the changes of one
    /// pasteboard's lifetime, which its nonce and name identify, and no others.
    package struct Version: Equatable {
        package let nonce: String
        package let pasteboardName: String
        package let changeCount: Int64

        /// Whether this change came before `other` on the same pasteboard in the same lifetime.
        package func precedes(_ other: Version) -> Bool {
            nonce == other.nonce && pasteboardName == other.pasteboardName && changeCount < other.changeCount
        }
    }

    /// Matches a device notification to the version returned by a write to that device.
    @MainActor
    package final class SendAcknowledgments {
        fileprivate private(set) var acknowledgedVersion: Version?
        private var inFlight = 0
        private var pending: [(version: Version, accept: @MainActor () -> Void)] = []

        package func replace(_ send: () async throws -> Version?) async rethrows {
            inFlight += 1
            defer {
                inFlight -= 1
                if inFlight == 0 {
                    let remaining = pending
                    pending.removeAll()
                    for change in remaining { change.accept() }
                }
            }
            guard let version = try await send() else { return }
            // Only the exact reply is an echo. A distinct copy observed during this send can still win,
            // even when the send replaced it on the device before replying.
            pending.removeAll { $0.version == version }
            if let acknowledgedVersion, version.precedes(acknowledgedVersion) { return }
            acknowledgedVersion = version
        }

        package func whenConfirmed(_ version: Version?, _ accept: @escaping @MainActor () -> Void) {
            if let version, let acknowledgedVersion, version == acknowledgedVersion || version.precedes(acknowledgedVersion) { return }
            if let version, inFlight > 0 {
                pending.append((version, accept))
            } else {
                accept()
            }
        }
    }

    /// Declarations that need no device: Mac pasteboard snapshots, their writing and origin, and a device monitor's
    /// snapshots.
    @MainActor
    package struct Bindings {
        let abis: [NativeSwiftType: NativeType]
        /// The framework's error, which the device's pasteboard witnesses throw.
        package let failure: any Error
        /// `allResolved`: every type's data, so that neither pasteboard keeps promises that the other side must
        /// resolve after the transfer.
        let policy: NativeSwiftValue
        let deviceSnapshots: NativeAsyncStream
        let macSnapshots: NativeAsyncStream
        let capture: @MainActor (NSPasteboard) async throws -> NativeSwiftValue
        /// Writes an `allResolved` snapshot without suspending, so that nothing on the main actor changes the Mac
        /// pasteboard between a check of it and the write.
        let write: @MainActor (NativeSwiftValue, NSPasteboard) throws -> Int
        let changes: @MainActor (NSPasteboard) throws -> NativeSwiftValue
        /// Whether a snapshot's items originated on another pasteboard. A pasteboard's own change names itself as its
        /// origin, and a transfer leaves its source's origin on its destination.
        let isTransferred: @MainActor (NativeSwiftValue) throws -> Bool
        /// The change of its pasteboard that a snapshot holds, or nil when the snapshot names none.
        let version: @MainActor (NativeSwiftValue) throws -> Version?
        /// A new snapshot of a snapshot's items that names neither the snapshot's change nor its origin, so that a
        /// pasteboard it is written to holds the items as its own change.
        let unstampedCopy: @MainActor (NativeSwiftValue) throws -> NativeSwiftValue
        let snapshotStream: @MainActor (NativeSwiftValue) throws -> NativeSwiftValue
        let invalidate: @MainActor (NativeSwiftValue) throws -> Void

        package init(runtime: ABIRuntime) async throws {
            let errorType = try await runtime.resolve(.swift(.type("CoreDevice.CoreDeviceError")))
            let sampleError = try await errorType.resolve(.swift(.staticGetter("ioError", as: (() -> NativeSwiftValue).self,
                valueABIs: [errorType: try .opaque(named: errorType.name)])))
            let owner = try unsafe sampleError.unsafeInvoke()
            // Open the framework's actual Error representation instead of mirroring its resilient layout.
            guard let failure = try owner.withCopy({ $0 as? any Error }) else {
                throw RemoteScreenError.unavailable("pasteboard-error-type", "The native pasteboard error type could not be resolved.")
            }
            try await self.init(runtime: runtime, failure: failure)
        }

        private init<Failure: Error>(runtime: ABIRuntime, failure: Failure) async throws {
            let snapshotType = try await runtime.resolve(.swift(.type("CoreDeviceUtilities.PasteboardSnapshot")))
            let metadataType = try await runtime.resolve(.swift(.type("CoreDeviceUtilities.PasteboardSnapshotMetadata")))
            let policyType = try await runtime.resolve(.swift(.type("CoreDeviceUtilities.PasteboardDataInclusionPolicy")))
            let itemType = try await runtime.resolve(.swift(.type("CoreDeviceUtilities.PasteboardItem")))
            let monitorType = try await runtime.resolve(.swift(.type("CoreDevice.PasteboardMonitorSession")))
            let abis = try Dictionary(uniqueKeysWithValues: [snapshotType, metadataType, policyType, itemType].map {
                ($0, try NativeType.opaque(named: $0.name))
            })
            let (deviceSnapshots, macSnapshots) = try await runtime.prepare { runtime in
                (try NativeAsyncStream(runtime: runtime, element: snapshotType, throwing: true),
                 try NativeAsyncStream(runtime: runtime, element: snapshotType, throwing: false))
            }
            let policy = try policyType.makeEnumCase(named: "allResolved")
            let capture = try await snapshotType.resolve(.swift(.initializer("init(from:dataPolicy:)",
                as: ((NSPasteboard, NativeSwiftValue) async throws(Failure) -> NativeSwiftValue).self, valueABIs: abis)))
            let write = try await snapshotType.resolve(.swift(.method("write(to:)",
                as: ((NSPasteboard) throws(Failure) -> Int).self, valueABIs: abis,
                receiverABI: .opaque(named: snapshotType.name))))
            let changes = try await snapshotType.resolve(.swift(.staticMethod("changes(on:dataPolicy:)",
                as: ((NSPasteboard, NativeSwiftValue) -> NativeSwiftValue).self,
                valueABIs: abis.merging(macSnapshots.abis) { a, _ in a })))
            let metadata = try await snapshotType.resolve(.swift(.getter("metadata", as: (() -> NativeSwiftValue?).self,
                valueABIs: abis, receiverABI: .opaque(named: snapshotType.name))))
            let source = try await snapshotType.resolve(.swift(.getter("sourceMetadata", as: (() -> NativeSwiftValue?).self,
                valueABIs: abis, receiverABI: .opaque(named: snapshotType.name))))
            let isSame = try await metadataType.resolve(.swift(.staticMethod("==(_:_:)",
                as: ((NativeSwiftValue, NativeSwiftValue) -> Bool).self, valueABIs: abis)))
            let nonce = try await metadataType.resolve(.swift(.getter("nonce", as: (() -> String).self,
                valueABIs: abis, receiverABI: .opaque(named: metadataType.name))))
            let pasteboardName = try await metadataType.resolve(.swift(.getter("pasteboardName", as: (() -> String).self,
                valueABIs: abis, receiverABI: .opaque(named: metadataType.name))))
            let changeCount = try await metadataType.resolve(.swift(.getter("changeCount", as: (() -> Int64).self,
                valueABIs: abis, receiverABI: .opaque(named: metadataType.name))))
            let items = try await snapshotType.resolve(.swift(.getter("items", as: (() -> [NativeSwiftValue]).self,
                valueABIs: abis, receiverABI: .opaque(named: snapshotType.name))))
            let makeSnapshot = try await snapshotType.resolve(.swift(.initializer("init(items:metadata:sourceMetadata:)",
                as: (([NativeSwiftValue], NativeSwiftValue?, NativeSwiftValue?) -> NativeSwiftValue).self, valueABIs: abis)))
            let stream = try await monitorType.resolve(.swift(.getter("snapshotStream", as: (() -> NativeSwiftValue).self,
                valueABIs: deviceSnapshots.abis)))
            let invalidate = try await monitorType.resolve(.swift(.method("invalidate()", as: (() -> Void).self)))
            self.abis = abis
            self.failure = failure
            self.policy = policy
            self.deviceSnapshots = deviceSnapshots
            self.macSnapshots = macSnapshots
            // An initializer owns its arguments, so passing the shared policy would consume it for every later call.
            self.capture = { pasteboard in try await unsafe capture.unsafeInvoke(pasteboard, policy.copy()) }
            self.write = { snapshot, pasteboard in try unsafe write.unsafeInvoke(on: snapshot, pasteboard) }
            self.changes = { pasteboard in try unsafe changes.unsafeInvoke(pasteboard, policy) }
            isTransferred = { snapshot in
                guard let origin = try unsafe source.unsafeInvoke(on: snapshot) else { return false }
                guard let own = try unsafe metadata.unsafeInvoke(on: snapshot) else { return true }
                return try unsafe !isSame.unsafeInvoke(origin, own)
            }
            version = { snapshot in
                guard let own = try unsafe metadata.unsafeInvoke(on: snapshot) else { return nil }
                return try unsafe Version(nonce: nonce.unsafeInvoke(on: own), pasteboardName: pasteboardName.unsafeInvoke(on: own),
                                          changeCount: changeCount.unsafeInvoke(on: own))
            }
            // Each call copies the items into a new array, which the initializer owns.
            unstampedCopy = { snapshot in try unsafe makeSnapshot.unsafeInvoke(items.unsafeInvoke(on: snapshot), nil, nil) }
            snapshotStream = { session in try unsafe stream.unsafeInvoke(on: session) }
            self.invalidate = { session in try unsafe invalidate.unsafeInvoke(on: session) }
        }
    }

    /// The device's pasteboard implementation, whose protocol witnesses only an actual device provides.
    @MainActor
    private struct Service {
        let current: @MainActor () async throws -> NativeSwiftValue
        /// Replaces the device's pasteboard and returns its resulting snapshot.
        let replace: @MainActor (NativeSwiftValue) async throws -> NativeSwiftValue
        let monitor: @MainActor () async throws -> NativeSwiftValue

        init<Failure: Error>(implementation: NativeSwiftValue, bindings: Bindings, failure: Failure) async throws {
            let (name, policy, abis) = (CoreDevicePasteboardTransport.devicePasteboard, bindings.policy, bindings.abis)
            let current = try await implementation.type.resolve(.swift(.method(
                "CoreDevice.PasteboardProtocol.currentPasteboardSnapshot(pasteboardName:dataPolicy:)",
                as: ((String, NativeSwiftValue) async throws(Failure) -> NativeSwiftValue).self, valueABIs: abis)))
            let replace = try await implementation.type.resolve(.swift(.method(
                "CoreDevice.PasteboardProtocol.setPasteboardContents(pasteboardName:pasteboardSnapshot:)",
                as: ((String, NativeSwiftValue) async throws(Failure) -> NativeSwiftValue).self, valueABIs: abis)))
            let monitor = try await implementation.type.resolve(.swift(.method(
                "CoreDevice.PasteboardProtocol.monitorPasteboardChanges(pasteboardName:dataPolicy:includeInitialState:)",
                as: ((String, NativeSwiftValue, Bool) async throws(Failure) -> NativeSwiftValue).self, valueABIs: abis)))
            self.current = { try await unsafe current.unsafeInvoke(on: implementation, name, policy) }
            self.replace = { snapshot in try await unsafe replace.unsafeInvoke(on: implementation, name, snapshot) }
            // Turning synchronization on transfers nothing until the next change.
            self.monitor = { try await unsafe monitor.unsafeInvoke(on: implementation, name, policy, false) }
        }
    }

    /// The pasteboard of a simulator whose CoreDevice record has said it has one.
    package static func make(remote: CoreDeviceRemoteScreenDevice) async throws -> CoreDevicePasteboardTransport {
        let bindings = try await remote.runtime.prepare { try await Bindings(runtime: $0) }
        return CoreDevicePasteboardTransport(remote: remote, bindings: bindings)
    }

    private init(remote: CoreDeviceRemoteScreenDevice, bindings: Bindings) {
        self.remote = remote
        self.bindings = bindings
    }

    package func read(into pasteboard: NSPasteboard) async throws -> Int {
        let snapshot = try await service().current()
        return try bindings.write(snapshot, pasteboard)
    }

    package func send(_ pasteboard: NSPasteboard) async throws {
        let snapshot = try await bindings.capture(pasteboard)
        try await replace(snapshot, on: service())
    }

    package func observeDeviceChanges(into pasteboard: NSPasteboard,
                                     _ changed: @escaping DevicePasteboardObserver) async throws {
        let bindings = bindings
        let session = try await service().monitor()
        do {
            try await bindings.deviceSnapshots.forEach(bindings.snapshotStream(session)) { snapshot in
                // The change that a send from the Mac made would only bring the Mac's pasteboard back.
                guard try !bindings.isTransferred(snapshot) else { return }
                // A change that an acknowledged send already replaced is reported late. It would carry the device's
                // older pasteboard over the send's, and cancel the transfers that the app queued after the send.
                let version = try bindings.version(snapshot)
                changed({ apply in
                    try await self.write(snapshot, version: version, into: pasteboard, apply: apply)
                }, { accept in self.sends.whenConfirmed(version, accept) })
            }
        } catch {
            do { try bindings.invalidate(session) }
            catch let cleanup {
                throw RemoteScreenError.io("pasteboard-observation", "\(error.localizedDescription)\nPasteboard observation cleanup failed: \(cleanup.localizedDescription)")
            }
            throw error
        }
        try bindings.invalidate(session)
    }

    package func observeChanges(of pasteboard: NSPasteboard,
                               _ changed: @escaping @MainActor (_ send: @escaping @MainActor () async throws -> Void) -> Void) async throws {
        let bindings = bindings
        try await bindings.macSnapshots.forEach(bindings.changes(pasteboard)) { snapshot in
            // A device's pasteboard that a transfer wrote here would only go back to a device.
            guard try !bindings.isTransferred(snapshot) else { return }
            // The observation can report a copy after the pasteboard changed again, as when a device's write
            // replaced it. The copy would carry the older pasteboard over the device's, and reporting it would also
            // cancel the transfers queued for the later change.
            let version = try bindings.version(snapshot)
            guard Self.isCurrent(version, on: pasteboard) else { return }
            changed {
                let service = try await self.service()
                guard Self.isCurrent(version, on: pasteboard) else { return }
                try await self.replace(snapshot, on: service)
            }
        }
    }

    /// Applies the device change if its observation is still current.
    /// If a later send already replaced it on the device, restores this latest observed copy there.
    /// The Mac copy retains its origin so observation does not send it back.
    private func write(_ snapshot: NativeSwiftValue, version: Version?, into pasteboard: NSPasteboard,
                       apply: ApplyDevicePasteboard) async throws -> Int? {
        if let version, let acknowledgedVersion = sends.acknowledgedVersion, version.precedes(acknowledgedVersion) {
            // The device kept its pasteboard when it was sent its own change back. The items go from a pasteboard of
            // their own instead, as a Mac copy does, so that the device's resulting change names that pasteboard as
            // its origin and its observation does not report it, even before the device acknowledges it.
            let relay = NSPasteboard.withUniqueName()
            defer { relay.releaseGlobally() }
            _ = try bindings.write(bindings.unstampedCopy(snapshot), relay)
            try await replace(bindings.capture(relay), on: service())
        }
        return try apply { try bindings.write(snapshot, pasteboard) }
    }

    /// Replaces the device's pasteboard with `snapshot`, and keeps the version the device acknowledges for the result.
    private func replace(_ snapshot: NativeSwiftValue, on service: Service) async throws {
        try await sends.replace {
            try await bindings.version(service.replace(snapshot))
        }
    }

    /// Whether `pasteboard` still holds the change that `version` names. A change that names none counts as current.
    private static func isCurrent(_ version: Version?, on pasteboard: NSPasteboard) -> Bool {
        guard let version else { return true }
        return version.changeCount == Int64(pasteboard.changeCount)
    }

    private func service() async throws -> Service {
        if let resolvedService { return resolvedService }
        let implementation = try await remote.implementation(capability: "PasteboardCapability", feature: Self.feature)
        let service = try await Service(implementation: implementation, bindings: bindings, failure: bindings.failure)
        resolvedService = service
        return service
    }
}
