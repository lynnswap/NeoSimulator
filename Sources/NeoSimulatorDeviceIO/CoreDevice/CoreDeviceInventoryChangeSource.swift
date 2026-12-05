import ABIBridge
import Foundation

/// A listed device's native record and the observations that keep it current.
package struct CoreDeviceInventoryMember {
    package let identity: ObjectIdentifier
    package let read: @MainActor () throws -> CoreDeviceInventoryRecord
    package let follow: @MainActor (@escaping @MainActor @Sendable () -> Void) async throws -> Void

    package init(identity: ObjectIdentifier, read: @escaping @MainActor () throws -> CoreDeviceInventoryRecord,
                 follow: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) async throws -> Void) {
        self.identity = identity
        self.read = read
        self.follow = follow
    }
}

@MainActor
package protocol DeviceInventoryChangeSource {
    func initialize() async throws
    func follow(onReady: @escaping @MainActor () -> Void,
                onMembership: @escaping @MainActor ([String: CoreDeviceInventoryMember]) -> Void) async throws
}

@MainActor
package final class CoreDeviceInventoryChangeSource: DeviceInventoryChangeSource {
    package init() {}

    @MainActor
    private final class ListedDevice {
        let value: AnyObject

        init(_ value: AnyObject) { self.value = value }

        func follow(_ streams: [CoreDeviceRecordChanges], changed: @escaping @MainActor @Sendable () -> Void) async throws {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for stream in streams {
                    group.addTask { try await self.follow(stream, changed) }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }

        private func follow(_ stream: CoreDeviceRecordChanges, _ changed: @MainActor @Sendable () -> Void) async throws {
            try await stream.follow(on: value, changed)
        }
    }

    private struct Bindings {
        let manager: NativeSwiftValue
        let changes: NativeSwiftMethod<() -> NativeSwiftValue>

        @MainActor init() async throws {
            manager = try await CoreDeviceRuntime.deviceManagerIncludingSimulators()
            let runtime = ABIRuntime.shared
            let managerType = try await runtime.resolve(.swift(.type("CoreDevice.DeviceManager")))
            let remote = try await runtime.resolve(.swift(.type("CoreDevice.RemoteDevice")))
            let dictionary = try await runtime.resolve(.swift(.type("Swift.Dictionary",
                genericArguments: [.type(UUID.self), .type(remote)])))
            let stream = try await runtime.resolve(.swift(.type("Swift.AsyncThrowingStream",
                genericArguments: [.type(dictionary), .type((any Error).self)])))
            // AsyncThrowingStream is not @frozen in the SDK; its getter returns the closed value indirectly.
            changes = try await managerType.resolve(.swift(.getter("deviceChanges", as: (() -> NativeSwiftValue).self,
                valueABIs: [stream: try .opaque(named: stream.name)])))
        }
    }

    private var bindings: Bindings?
    package func initialize() async throws {
        let bindings = try await ABIRuntime.shared.prepare { _ in try await Bindings() }
        try Task.checkCancellation()
        try await CoreDeviceRuntime.initializeDeviceManager()
        try Task.checkCancellation()
        self.bindings = bindings
    }

    package func follow(onReady: @escaping @MainActor () -> Void,
                        onMembership: @escaping @MainActor ([String: CoreDeviceInventoryMember]) -> Void) async throws {
        let (read, streams) = try await ABIRuntime.shared.prepare { runtime in
            let device = try await runtime.resolve(.swift(.type("CoreDevice.RemoteDevice")))
            let info = try await runtime.resolve(.swift(.type("CoreDeviceProtocols.DeviceInfo")))
            let capability = try await runtime.resolve(.swift(.type("CoreDevice.Capability")))
            let set = try await runtime.resolve(.swift(.type("Swift.Set", genericArguments: [.type(capability)])))
            let infoChanges = try await CoreDeviceRecordChanges("deviceInfoChanges", device: device, element: info, runtime: runtime)
            let capabilityChanges = try await CoreDeviceRecordChanges("capabilityChanges", device: device, element: set, runtime: runtime)
            return (try await CoreDeviceInventory.prepareRecordReader(runtime: runtime), [infoChanges, capabilityChanges])
        }
        try await followMembership(onReady: onReady) { devices in
            let members = devices.map { identifier, device in
                let listed = ListedDevice(device)
                return (identifier.uuidString, CoreDeviceInventoryMember(identity: ObjectIdentifier(device), read: {
                    try read(identifier, listed.value)
                }, follow: { try await listed.follow(streams, changed: $0) }))
            }
            onMembership(Dictionary(uniqueKeysWithValues: members))
        }
    }

    /// Screen record discovery needs only changes to the set of available devices.
    func followMembership(onReady: @MainActor () -> Void, onChange: @MainActor ([UUID: AnyObject]) -> Void) async throws {
        guard let bindings else {
            throw DeviceIOError.unavailable("device-inventory-observation", "Device observation has not been initialized.")
        }
        let owner = try unsafe bindings.changes.unsafeInvoke(on: bindings.manager)
        defer { withExtendedLifetime(owner) {} }
        guard let sequence = try owner.withCopy({ $0 as? any AsyncSequence }) else {
            throw DeviceIOError.unavailable("device-inventory-observation", "Connected-device changes could not be observed.")
        }
        try await follow(sequence, onReady: onReady, onChange: onChange)
    }

    private func follow<S: AsyncSequence>(_ sequence: S, onReady: @MainActor () -> Void,
                                          onChange: @MainActor ([UUID: AnyObject]) -> Void) async throws {
        var iterator = sequence.makeAsyncIterator()
        try Task.checkCancellation()
        onReady()
        while let element = try await iterator.next(isolation: #isolation) {
            try Task.checkCancellation()
            guard let devices = element as? [UUID: AnyObject] else {
                throw DeviceIOError.unavailable("device-inventory-observation", "Connected-device changes could not be observed.")
            }
            onChange(devices)
        }
    }
}

@MainActor
struct CoreDeviceRecordChanges {
    private let getter: NativeSwiftMethod<() -> NativeSwiftValue>

    init(_ property: String, device: NativeSwiftType, element: NativeSwiftType, runtime: ABIRuntime) async throws {
        let stream = try await runtime.resolve(.swift(.type("Swift.AsyncThrowingStream",
            genericArguments: [.type(element), .type((any Error).self)])))
        getter = try await device.resolve(.swift(.getter(property, as: (() -> NativeSwiftValue).self,
            valueABIs: [stream: try .opaque(named: stream.name)])))
    }

    func follow(on device: Any, _ changed: @MainActor () -> Void) async throws {
        try Task.checkCancellation()
        let owner = try unsafe getter.unsafeInvoke(on: device)
        defer { withExtendedLifetime(owner) {} }
        guard let sequence = try owner.withCopy({ $0 as? any AsyncSequence }) else {
            throw DeviceIOError.unavailable("device-info-observation", "The device's changes could not be observed.")
        }
        try await follow(sequence, changed)
    }

    private func follow<S: AsyncSequence>(_ sequence: S, _ changed: @MainActor () -> Void) async throws {
        var iterator = sequence.makeAsyncIterator()
        while try await iterator.next(isolation: #isolation) != nil {
            try Task.checkCancellation()
            changed()
        }
    }
}
