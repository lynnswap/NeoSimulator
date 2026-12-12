import Foundation
import NeoSimulatorDeviceIO

/// A simulator belongs to one device set; a UDID alone is not a session key.
public struct SimulatorDeviceIdentifier: Hashable, Codable, Sendable, Comparable {
    /// The simulator's UDID.
    public let identifier: String
    /// The normalized path of the simulator's device set, or `nil` for Xcode's default device set.
    public let deviceSetPath: String?
    /// Creates an identifier for a simulator.
    ///
    /// - Parameters:
    ///   - identifier: The simulator's UDID.
    ///   - deviceSetPath: The path of the simulator's device set, or `nil` for Xcode's default device set.
    public init(_ identifier: String, deviceSetPath: String? = nil) {
        self.identifier = identifier
        self.deviceSetPath = deviceSetPath.map(DeviceAddress.normalized(path:))
    }
    package var queryItems: [URLQueryItem] {
        [URLQueryItem(name: "udid", value: identifier)]
            + (deviceSetPath.map { [URLQueryItem(name: "deviceSetPath", value: $0)] } ?? [])
    }
    package var preferenceIdentifier: String {
        guard let path = deviceSetPath else { return identifier }
        return "set:\(path.utf8.count):\(path):\(identifier)"
    }
    /// Returns whether `lhs` sorts before `rhs`. The order is stable and has no other meaning.
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.preferenceIdentifier < rhs.preferenceIdentifier }
}

extension SimulatorDevice {
    package var identity: SimulatorDeviceIdentifier { SimulatorDeviceIdentifier(identifier, deviceSetPath: deviceSetPath) }
}

extension SimulatorDeviceRecord {
    package var identity: SimulatorDeviceIdentifier { SimulatorDeviceIdentifier(identifier, deviceSetPath: deviceSetPath) }
    package var simulatorState: SimulatorDeviceState { SimulatorDeviceState(rawValue: state) ?? .unknown }
    package var family: SimulatorDeviceFamily { SimulatorDeviceFamily(rawValue: productFamily) ?? .unknown }
}

extension SimulatorDeviceSnapshot {
    init(_ record: SimulatorDeviceRecord) {
        self.init(id: record.identity, name: record.name, descriptiveName: record.descriptiveName,
                  runtimeIdentifier: record.runtimeIdentifier, runtimeName: record.runtimeName,
                  family: record.family, modelName: record.deviceTypeName, state: record.simulatorState,
                  lastBootDate: record.lastBootDate)
    }
}
