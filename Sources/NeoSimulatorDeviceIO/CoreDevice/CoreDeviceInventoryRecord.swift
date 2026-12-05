import Foundation

/// The values that inventory reads from a CoreDevice remote device.
package struct CoreDeviceInventoryRecord: Sendable {
    package struct BuildUpdate: Sendable {
        package let trainProgram: String?
        package let revisionComponents: [UInt]
        package let revisionExtraString: String?
        package let factoryIdentifier: UInt?
    }

    /// The Mach CPU identifiers reported by the device's hardware properties.
    package struct CPUType: Equatable, Sendable {
        package let type: Int32
        package let subtype: Int32

        package init(type: Int32, subtype: Int32) { self.type = type; self.subtype = subtype }
    }

    /// The CoreDevice identifier passed to devicectl, which can differ from `udid`.
    package let identifier: String
    package let udid: String?
    /// CoreDevice fidelity, including values that this client does not classify yet.
    package let reality: String
    /// The device-reported name before applying display fallbacks.
    package let reportedName: String?
    package let modelIdentifier: String?
    package let modelName: String?
    package let cpuType: CPUType?
    package let platform: String?
    package let osVersion: String?
    package let osBuild: String?
    /// DeviceInfo.osBuildUpdate: the supplemental build when one is reported, otherwise the base build.
    package let osBuildUpdate: BuildUpdate?
    package let connectionState: String?
    package let pairingState: String?
    package let transportType: String?
    package let bootState: String?
    /// CoreDevice's raw preparedness bitset, when supplied by the inventory.
    package let preparednessState: Int?
    package let capabilities: Set<String>
    package let lastConnectedAt: Date?
    package let visibilityClass: String?

    package init(identifier: String, udid: String? = nil, reality: String, reportedName: String? = nil,
         modelIdentifier: String? = nil, modelName: String? = nil, cpuType: CPUType? = nil, platform: String? = nil,
         osVersion: String? = nil, osBuild: String? = nil, osBuildUpdate: BuildUpdate? = nil,
         connectionState: String? = nil, pairingState: String? = nil, transportType: String? = nil, bootState: String? = nil,
         preparednessState: Int? = nil, capabilities: Set<String> = [], lastConnectedAt: Date? = nil, visibilityClass: String? = nil) {
        self.identifier = identifier
        self.udid = udid
        self.reality = reality
        self.reportedName = reportedName
        self.modelIdentifier = modelIdentifier
        self.modelName = modelName
        self.cpuType = cpuType
        self.platform = platform
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.osBuildUpdate = osBuildUpdate
        self.connectionState = connectionState
        self.pairingState = pairingState
        self.transportType = transportType
        self.bootState = bootState
        self.preparednessState = preparednessState
        self.capabilities = capabilities
        self.lastConnectedAt = lastConnectedAt
        self.visibilityClass = visibilityClass
    }
}
