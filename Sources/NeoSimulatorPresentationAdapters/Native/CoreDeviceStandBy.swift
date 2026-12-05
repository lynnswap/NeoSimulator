import ABIBridge
import Foundation
import NeoSimulatorDeviceIO
import NeoSimulatorKit

/// Presents a device's StandBy through CoreDevice, as `devicectl device settings standby --duration` does.
///
/// A folding iPhone's guest does not present StandBy for the notification that other devices take. It presents StandBy
/// while CoreDevice holds it presented, and then only with its lock screen showing and in a pose that stands on its own:
/// closed in landscape right, partially open in either portrait, or open flat in portrait (iOS 27.2). CoreDevice refuses
/// a presentation in any other state with an error that says so.
@MainActor
package final class CoreDeviceStandBy: DeviceStandBy {
    package static let feature = "com.apple.coredevice.feature.standby"

    enum PresentationMethod: String {
        case present = "_$s10CoreDevice15StandByProtocolP07presentcD0AA0cD7SessionCyYaKFTj"
        case show = "_$s10CoreDevice15StandByProtocolP04showcD0AA0cD7SessionCyYaAA0aB5ErrorVYKFTj"

        @MainActor
        static func resolve(_ lookup: (Self) async throws -> Void) async throws -> Self {
            do {
                try await lookup(.present)
                return .present
            } catch ABIResolutionError.declarationNotFound {
                try await lookup(.show)
                return .show
            }
        }
    }

    /// What can be prepared before asking a device for its capability implementation.
    @MainActor
    package struct Bindings {
        let present: @MainActor (NativeSwiftValue) async throws -> NativeSwiftValue
        let invalidate: NativeSwiftMethod<() -> Void>

        package static func prepareIfAvailable(runtime: ABIRuntime = .shared) async throws -> Self? {
            do {
                return try await runtime.prepare { try await Self(runtime: $0) }
            } catch ABIResolutionError.declarationNotFound {
                return nil
            }
        }

        package init(runtime: ABIRuntime) async throws {
            _ = try await runtime.resolve(.swift(.type("CoreDevice.StandByCapability")))
            let session = try await runtime.resolve(.swift(.type("CoreDevice.StandBySession")))
            invalidate = try await session.resolve(.swift(.method("invalidate()", as: (() -> Void).self)))
            let method = try await PresentationMethod.resolve {
                _ = try await runtime.resolve(.swift(.symbol(machOName: $0.rawValue)),
                    in: .framework(named: "CoreDevice"), loading: .loadedOnly)
            }
            switch method {
            case .present:
                present = Self.presenter("CoreDevice.StandByProtocol.presentStandBy()", throwing: (any Error).self)
            case .show:
                // The older requirement throws CoreDeviceError using its native value convention.
                let errorType = try await runtime.resolve(.swift(.type("CoreDevice.CoreDeviceError")))
                guard let failureType = try errorType.makeMetatypeValue().withCopy({ $0 as? any Error.Type }) else {
                    throw RemoteScreenError.unavailable("standby-error-type", "The native StandBy error type could not be resolved.")
                }
                present = Self.presenter("CoreDevice.StandByProtocol.showStandBy()", throwing: failureType)
            }
        }

        private static func presenter<Failure: Error>(_ name: String, throwing: Failure.Type)
            -> @MainActor (NativeSwiftValue) async throws -> NativeSwiftValue {
            { implementation in
                let method = try await implementation.type.resolve(.swift(.method(name,
                    as: (() async throws(Failure) -> NativeSwiftValue).self)))
                return try await unsafe method.unsafeInvoke(on: implementation)
            }
        }
    }

    private let bindings: Bindings
    /// The device's record once CoreDevice is connected to it, or nil when that record lists no StandBy.
    private let remote: @MainActor () async throws -> CoreDeviceRemoteScreenDevice?
    /// CoreDevice's presentation, which lasts until it is invalidated or released.
    private var presentation: NativeSwiftValue?
    private var stopped = false

    package var isPresented: Bool { presentation != nil }

    package init(bindings: Bindings, remote: @escaping @MainActor () async throws -> CoreDeviceRemoteScreenDevice?) {
        self.bindings = bindings
        self.remote = remote
    }

    package func present() async throws {
        guard presentation == nil, !stopped else { return }
        guard let remote = try await remote() else {
            throw RemoteScreenError.unavailable("standby-capability", "CoreDevice offers no StandBy for this device.")
        }
        let implementation = try await remote.implementation(capability: "StandByCapability", feature: Self.feature)
        let session = try await bindings.present(implementation)
        // The display ended meanwhile, so nothing would let go of what CoreDevice now holds.
        guard !stopped else {
            try unsafe bindings.invalidate.unsafeInvoke(on: session)
            throw CancellationError()
        }
        presentation = session
    }

    package func dismiss() throws {
        guard let presentation else { return }
        self.presentation = nil
        try unsafe bindings.invalidate.unsafeInvoke(on: presentation)
    }

    /// Lets go of StandBy with the display this belongs to, and of a presentation that answers later.
    package func stop() {
        stopped = true
        do { try dismiss() } catch { hostLog("Could not let go of the device's StandBy: \(error.localizedDescription)") }
    }
}
