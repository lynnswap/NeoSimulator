import NeoSimulatorDeviceIO
import Foundation

package enum InventoryDevice: Equatable, Sendable, Identifiable {
    case simulator(SimulatorHostDevice)
    case remote(CoreDeviceDevice)

    package var id: DeviceInventoryID {
        switch self {
        case .simulator(let device): .simulator(udid: device.identifier, deviceSetPath: device.deviceSetPath)
        case .remote(let device): .coreDevice(device.identifier)
        }
    }

    package var kind: DeviceInventoryKind {
        switch self {
        case .simulator: .simulator
        case .remote(let device): device.kind
        }
    }

    package var name: String {
        switch self {
        case .simulator(let device): device.name
        case .remote(let device): device.name
        }
    }

    package var modelIdentifier: String? {
        switch self {
        case .simulator(let device): device.modelIdentifier
        case .remote(let device): device.modelIdentifier
        }
    }

    package var operatingSystem: String? {
        switch self {
        case .simulator(let device): device.runtimeName
        case .remote(let device):
            [device.platform, device.osVersion].compactMap { $0 }.joined(separator: " ").nilIfEmpty
        }
    }

    package var isAvailable: Bool {
        switch self {
        case .simulator(let device): device.isAvailable
        case .remote(let device): device.isAvailable
        }
    }

    package var capabilities: Set<String> {
        switch self {
        case .simulator(let device): device.capabilities
        case .remote(let device): device.capabilities
        }
    }

    /// Latest known creation, use, or connection time for the device.
    package var lastActivityDate: Date? {
        switch self {
        case .simulator(let device):
            [device.createdAt, device.lastUsedAt, device.coreDevice?.lastConnectedAt].compactMap { $0 }.max()
        case .remote(let device): device.lastConnectedAt
        }
    }

    /// CoreDevice connection time; custom device sets do not borrow default-set metadata.
    package var lastConnectionDate: Date? {
        switch self {
        case .simulator(let device): device.coreDevice?.lastConnectedAt
        case .remote(let device): device.lastConnectedAt
        }
    }
}

package struct DeviceInventoryIssue: Sendable {
    package enum Source: Hashable, Sendable {
        /// A nil Xcode means installation discovery failed before any catalog could be read.
        case simulators(xcodeURL: URL?, deviceSetPath: String?)
        case coreDevice
        case rendererOwnership
        case simulatorBootDates(xcodeURL: URL, deviceSetPath: String?)
    }

    package let source: Source
    package let error: any Error

    package init(source: Source, error: any Error) {
        self.source = source
        self.error = error
    }
}

package enum DeviceInventorySource: Hashable, Sendable {
    case simulators, coreDevice

    package func includes(_ device: InventoryDevice) -> Bool {
        (device.kind == .simulator) == (self == .simulators)
    }

    func includes(_ issue: DeviceInventoryIssue) -> Bool {
        (issue.source == .coreDevice) == (self == .coreDevice)
    }
}

/// Devices from successful sources remain present when another source fails. A device absent from a snapshot has gone
/// only if no source that listed it failed, which ``retains(_:)`` decides for the registry.
package struct DeviceInventorySnapshot: Sendable {
    package let devices: [InventoryDevice]
    package let issues: [DeviceInventoryIssue]
    /// The catalogs that listed each device. A simulator can be listed by several Xcodes.
    package let sources: [DeviceInventoryID: Set<DeviceInventoryIssue.Source>]
    /// CoreDevice's default-set simulator metadata, when CoreDevice was successfully read.
    package let simulatorMetadata: [String: CoreDeviceDevice]?

    package init(devices: [InventoryDevice], issues: [DeviceInventoryIssue],
                 sources: [DeviceInventoryID: Set<DeviceInventoryIssue.Source>] = [:],
                 simulatorMetadata: [String: CoreDeviceDevice]? = nil) {
        self.devices = devices
        self.issues = issues
        self.sources = sources
        self.simulatorMetadata = simulatorMetadata
    }

    package func sources(of device: InventoryDevice) -> Set<DeviceInventoryIssue.Source> {
        sources[device.id] ?? [device.defaultInventorySource]
    }

    /// Whether a device that these sources listed, and this snapshot does not, may still exist. A nil Xcode means that
    /// discovery failed before any simulator catalog could be read.
    package func retains(_ sources: Set<DeviceInventoryIssue.Source>) -> Bool {
        issues.contains { issue in
            switch issue.source {
            case .simulators(nil, _):
                sources.contains { if case .simulators = $0 { true } else { false } }
            case .simulators, .coreDevice:
                sources.contains(issue.source)
            case .rendererOwnership, .simulatorBootDates:
                false
            }
        }
    }

    package func didRead(_ source: DeviceInventoryIssue.Source) -> Bool { !issues.contains { $0.source == source } }

    package func addingCoreDevices(_ coreDevices: Self) -> Self {
        let simulators = devices.map { item -> InventoryDevice in
            guard case .simulator(let device) = item, device.deviceSetPath == nil,
                  let metadata = coreDevices.simulatorMetadata else { return item }
            return .simulator(device.withCoreDevice(metadata[device.identifier]))
        }
        return Self(devices: simulators + coreDevices.devices, issues: issues + coreDevices.issues,
                    sources: sources.merging(coreDevices.sources, uniquingKeysWith: { $0.union($1) }))
    }
}

extension InventoryDevice {
    fileprivate var defaultInventorySource: DeviceInventoryIssue.Source {
        switch self {
        case .simulator(let device): .simulators(xcodeURL: device.catalogXcodeURL, deviceSetPath: device.deviceSetPath)
        case .remote: .coreDevice
        }
    }
}

package enum LiveDeviceInventory {
    /// Reads one inventory source. Only cancellation throws: a stopped read observed nothing to publish.
    @concurrent
    package static func read(_ source: DeviceInventorySource, using reads: CommandReads) async throws -> DeviceInventorySnapshot {
        switch source {
        case .simulators: try await readSimulators(using: reads)
        case .coreDevice: try await readCoreDeviceInventory { try await readCoreDevices(using: reads) }
        }
    }

    @concurrent
    package static func readCoreDeviceInventory(_ read: @Sendable () async throws -> Data) async throws -> DeviceInventorySnapshot {
        do {
            let records = try CoreDeviceInventoryDecoder.decode(await read())
            let metadata = Dictionary(records.filter { $0.kind == .simulator }.map { ($0.udid ?? $0.identifier, $0) },
                                      uniquingKeysWith: { first, _ in first })
            let devices = records.filter { $0.kind != .simulator }.map(InventoryDevice.remote)
            return DeviceInventorySnapshot(devices: devices, issues: [], simulatorMetadata: metadata)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            NSLog("NeoSimulator physical device inventory: %@", error.localizedDescription)
            return DeviceInventorySnapshot(devices: [], issues: [.init(source: .coreDevice, error: error)])
        }
    }

    @concurrent
    package static func readCoreDevices(using runner: any CommandRunning & Sendable = SystemCommandRunner()) async throws -> Data {
        let result = try await runner.runCancellable(.devicectl(
            arguments: ["list", "devices", "--json-output", "-", "--quiet", "--timeout", String(DeviceOperationLimit.devicectlQuery)],
            policy: .cancellable))
        guard result.terminationStatus == 0 else {
            throw DeviceDomainError.io("coredevice-inventory", result.stderrText.isEmpty ? result.stdoutText : result.stderrText)
        }
        return result.stdout
    }

    /// A simulator uses the preferred Xcode; installed Xcodes are searched only when there is none.
    @concurrent
    package static func xcodeURL(for simulator: SimulatorHostDevice, preferring preferred: URL?, using reads: CommandReads) async throws -> URL {
        if let preferred { return preferred }
        let installations = try await XcodeInstallationInspector(reads: reads).discoverXcodes()
        var failures: [any Error] = []
        for installation in installations {
            do {
                let devices = try await reads.read {
                    try await SimulatorDeviceCatalog.read(xcodeURL: installation.applicationURL,
                        deviceSetPath: simulator.deviceSetPath, includeUnavailable: true)
                }
                if devices.contains(where: { $0.identifier == simulator.identifier && $0.isAvailable }) { return installation.applicationURL }
            } catch is CancellationError { throw CancellationError() }
            catch { failures.append(error) }
        }
        if let failure = failures.first { throw failure }
        throw DeviceInspectorError.unsupported("No installed Xcode can use this simulator's runtime.")
    }

    @concurrent
    private static func readSimulators(using reads: CommandReads) async throws -> DeviceInventorySnapshot {
        let installations: [XcodeInstallation]
        do { installations = try await XcodeInstallationInspector(reads: reads).discoverXcodes() }
        catch is CancellationError { throw CancellationError() }
        catch { return DeviceInventorySnapshot(devices: [], issues: [.init(source: .simulators(xcodeURL: nil, deviceSetPath: nil), error: error)]) }
        let testingPath = SimulatorDeviceSets.testingPath().flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        return try await SimulatorInventoryReader(
            installations: installations.map(\.applicationURL), testingDeviceSetPath: testingPath,
            readBootDates: { xcode, path in
                try await reads.read {
                    let set = try await SimulatorDeviceSet.load(xcodeURL: xcode, path: path)
                    let devices = try await set.refresh()
                    return Dictionary(devices.compactMap { device in
                        device.lastBootDate.map { (device.identifier, $0) }
                    }, uniquingKeysWith: { first, _ in first })
                }
            },
            readCatalog: { xcode, path in
                try await reads.read {
                    try await SimulatorDeviceCatalog.read(xcodeURL: xcode, deviceSetPath: path,
                        includeUnavailable: true, catalogXcodeURL: xcode)
                }
            }
        ).read()
    }
}

package struct SimulatorInventoryReader {
    package var installations: [URL]
    package var testingDeviceSetPath: String?
    package var readBootDates: ((URL, String?) async throws -> [String: Date])? = nil
    package var readCatalog: (URL, String?) async throws -> [SimulatorHostDevice]

    package nonisolated(nonsending) func read() async throws -> DeviceInventorySnapshot {
        var devices: [InventoryDevice] = []
        var positions: [DeviceInventoryID: Int] = [:]
        var issues: [DeviceInventoryIssue] = []
        var sources: [DeviceInventoryID: Set<DeviceInventoryIssue.Source>] = [:]
        for xcode in installations {
            let paths: [String?] = testingDeviceSetPath.map { [nil, $0] } ?? [nil]
            for path in paths {
                do {
                    let catalog = try await readCatalog(xcode, path)
                    var bootDates: [String: Date] = [:]
                    if catalog.contains(where: { $0.state == "Booted" }), let readBootDates {
                        do { bootDates = try await readBootDates(xcode, path) }
                        catch is CancellationError { throw CancellationError() }
                        catch { issues.append(.init(source: .simulatorBootDates(xcodeURL: xcode, deviceSetPath: path), error: error)) }
                    }
                    for record in catalog {
                        let device = record.inventoryCopy(ownerXcodeURL: record.ownerXcodeURL,
                                                          lastBootDate: record.state == "Booted" ? bootDates[record.identifier] : nil)
                        let item = InventoryDevice.simulator(device)
                        sources[item.id, default: []].insert(.simulators(xcodeURL: xcode, deviceSetPath: path))
                        if let position = positions[item.id] {
                            if !devices[position].isAvailable && item.isAvailable { devices[position] = item }
                            else if case .simulator(let previous) = devices[position], previous.state == "Booted",
                                    previous.lastBootDate == nil, let date = device.lastBootDate {
                                devices[position] = .simulator(previous.inventoryCopy(ownerXcodeURL: previous.ownerXcodeURL,
                                                                                     lastBootDate: date))
                            }
                        } else {
                            positions[item.id] = devices.count
                            devices.append(item)
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { issues.append(.init(source: .simulators(xcodeURL: xcode, deviceSetPath: path), error: error)) }
            }
        }
        return DeviceInventorySnapshot(devices: devices, issues: issues, sources: sources)
    }
}

extension SimulatorHostDevice {
    package func inventoryCopy(ownerXcodeURL: URL?, capabilities: Set<String>? = nil,
                               coreDevice: CoreDeviceDevice? = nil, state: String? = nil, lastBootDate: Date? = nil) -> Self {
        Self(identifier: identifier, name: name, descriptiveName: descriptiveName, runtimeIdentifier: runtimeIdentifier,
             runtimeName: runtimeName, productFamily: productFamily, state: state ?? self.state, ownerXcodeURL: ownerXcodeURL,
             catalogXcodeURL: catalogXcodeURL, deviceSetPath: deviceSetPath, modelIdentifier: modelIdentifier, deviceTypeIdentifier: deviceTypeIdentifier,
             isAvailable: isAvailable,
             lastUsedAt: lastUsedAt, lastBootDate: lastBootDate ?? self.lastBootDate, createdAt: createdAt,
             capabilities: capabilities ?? simulatorCapabilities, pairIdentifiers: pairIdentifiers,
             activePairedDeviceID: activePairedDeviceID, coreDevice: coreDevice ?? self.coreDevice)
    }

    package func withCoreDevice(_ record: CoreDeviceDevice?) -> Self {
        var device = self
        device.coreDevice = record
        return device
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Decodes the current properties schema only; deprecated hardware/device/connection fields are ignored.
package enum CoreDeviceInventoryDecoder {
    private struct Response: Decodable {
        struct Result: Decodable { let devices: [Device] }
        let result: Result
    }

    private struct Device: Decodable {
        struct Capability: Decodable { let featureIdentifier: String }
        let identifier: String
        let properties: Properties
        let capabilities: [Capability]?
        let visibilityClass: String?
    }

    private struct Properties: Decodable {
        struct Hardware: Decodable {
            struct CPU: Decodable { let type: UInt64; let subtype: UInt64 }
            let fidelity: String
            let udid: String?
            let productType: String?
            let marketingName: String?
            let cpuType: CPU?
            let osPlatform: String?

            private enum CodingKeys: String, CodingKey {
                case fidelity, reality, udid, productType, marketingName, cpuType, osPlatform, platform
            }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                // The host's CoreDevice installation supplies these names, independently of the selected Xcode.
                fidelity = try values.decodeIfPresent(String.self, forKey: .fidelity)
                    ?? values.decodeIfPresent(String.self, forKey: .reality) ?? "unknown"
                udid = try values.decodeIfPresent(String.self, forKey: .udid)
                productType = try values.decodeIfPresent(String.self, forKey: .productType)
                marketingName = try values.decodeIfPresent(String.self, forKey: .marketingName)
                cpuType = try values.decodeIfPresent(CPU.self, forKey: .cpuType)
                osPlatform = try values.decodeIfPresent(String.self, forKey: .osPlatform)
                    ?? values.decodeIfPresent(String.self, forKey: .platform)
            }
        }
        struct Software: Decodable {
            struct Version: Decodable { let stringValue: String }
            struct Builds: Decodable {
                struct Build: Decodable { let name: String }
                /// BuildUpdate's compared fields, with CoreDevice's Codable keys and types.
                struct Update: Decodable {
                    struct Revision: Decodable {
                        struct Extra: Decodable { let versionExtraString: String }
                        let components: [UInt]
                        let extraInfo: Extra?
                    }
                    let trainProgram: String?
                    let revisionVersion: Revision?
                    let factoryIdentifier: UInt?
                }
                private enum CodingKeys: String, CodingKey { case buildVersion, supplementalBuildVersion }
                let buildVersion: Build?
                let update: CoreDeviceBuildUpdate?

                init(from decoder: any Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    buildVersion = try values.decodeIfPresent(Build.self, forKey: .buildVersion)
                    // DeviceInfo.osBuildUpdate reads a reported supplemental build without falling back.
                    let key: CodingKeys = (try? values.decodeNil(forKey: .supplementalBuildVersion)) == false
                        ? .supplementalBuildVersion : .buildVersion
                    // Unusable comparison metadata leaves the device and its display build intact.
                    update = (try? values.decodeIfPresent(Update.self, forKey: key)).flatMap { update in
                        update.revisionVersion.flatMap {
                            CoreDeviceBuildUpdate(trainProgram: update.trainProgram, revisionComponents: $0.components,
                                                  revisionExtraString: $0.extraInfo?.versionExtraString,
                                                  factoryIdentifier: update.factoryIdentifier)
                        }
                    }
                }
            }
            let osVersionNumber: Version?
            let osBuildVersions: Builds?
        }
        struct State: Decodable {
            let name: String?
            let bootState: String?
            let preparednessState: Int?
            let visibilityClass: String?
        }
        struct Connection: Decodable {
            let state: String?
            let pairingState: String?
            let transportType: String?
            let lastConnectionDate: Double?
        }
        let hardware: Hardware
        let software: Software?
        let state: State?
        let connection: Connection?
    }

    package static func decode(_ data: Data) throws -> [CoreDeviceDevice] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        return response.result.devices.map { device in
            let properties = device.properties
            let kind: DeviceInventoryKind = switch properties.hardware.fidelity {
            case "simulated": .simulator
            case "physical": .physical
            case "virtual": .virtualMachine
            case let fidelity: .other(fidelity)
            }
            return CoreDeviceDevice(
                identifier: device.identifier, udid: properties.hardware.udid, kind: kind,
                name: properties.state?.name ?? properties.hardware.marketingName ?? properties.hardware.productType ?? device.identifier,
                reportedName: properties.state?.name,
                modelIdentifier: properties.hardware.productType, modelName: properties.hardware.marketingName,
                // CoreDevice can sign-extend Mach CPU identifiers into unsigned 64-bit JSON values.
                cpuType: properties.hardware.cpuType.map {
                    .init(type: Int32(truncatingIfNeeded: $0.type), subtype: Int32(truncatingIfNeeded: $0.subtype))
                },
                platform: properties.hardware.osPlatform, osVersion: properties.software?.osVersionNumber?.stringValue,
                osBuild: properties.software?.osBuildVersions?.buildVersion?.name,
                osBuildUpdate: properties.software?.osBuildVersions?.update,
                connectionState: properties.connection?.state, pairingState: properties.connection?.pairingState,
                transportType: properties.connection?.transportType, bootState: properties.state?.bootState,
                preparednessState: properties.state?.preparednessState,
                capabilities: Set((device.capabilities ?? []).map(\.featureIdentifier)),
                lastConnectedAt: properties.connection?.lastConnectionDate.map(Date.init(timeIntervalSinceReferenceDate:)),
                visibilityClass: properties.state?.visibilityClass ?? device.visibilityClass
            )
        }
    }
}

extension SimulatorHostDevice {
    package var inventoryID: DeviceInventoryID { .simulator(udid: identifier, deviceSetPath: deviceSetPath) }
}

package struct SimulatorHostDevice: Sendable, Equatable {
    package let identifier: String
    package let name: String
    package let descriptiveName: String
    package let runtimeIdentifier: String
    package let runtimeName: String
    package let productFamily: String
    package let state: String
    package let ownerXcodeURL: URL?
    /// The Xcode whose catalog listed this entry as available during an inventory read, if any.
    /// It records where the entry came from; `ownerXcodeURL` remains the renderer that owns the device.
    package let catalogXcodeURL: URL?
    package let deviceSetPath: String?
    package let modelIdentifier: String?
    /// CoreSimulator's device-type identifier, used with a runtime to validate companion creation.
    package let deviceTypeIdentifier: String?
    package let isAvailable: Bool
    package let lastUsedAt: Date?
    /// CoreSimulator's boot identity, independent of the last time the device was used.
    package let lastBootDate: Date?
    /// Creation date of the simulator's device directory, when available.
    package let createdAt: Date?
    private let simulatorCapabilities: Set<String>
    package var capabilities: Set<String> { coreDevice?.capabilities ?? simulatorCapabilities }
    package let pairIdentifiers: Set<String>
    /// The active companion in the same simulator device set, when the catalog identifies one.
    package let activePairedDeviceID: DeviceInventoryID?
    /// CoreDevice's matching default-set record, including host connection information.
    package private(set) var coreDevice: CoreDeviceDevice?

    package init(identifier: String, name: String, descriptiveName: String, runtimeIdentifier: String, runtimeName: String, productFamily: String, state: String, ownerXcodeURL: URL? = nil, catalogXcodeURL: URL? = nil, deviceSetPath: String? = nil, modelIdentifier: String? = nil, deviceTypeIdentifier: String? = nil, isAvailable: Bool = true, lastUsedAt: Date? = nil, lastBootDate: Date? = nil, createdAt: Date? = nil, capabilities: Set<String> = [], pairIdentifiers: Set<String> = [], activePairedDeviceID: DeviceInventoryID? = nil, coreDevice: CoreDeviceDevice? = nil) {
        self.identifier = identifier
        self.name = name
        self.descriptiveName = descriptiveName
        self.runtimeIdentifier = runtimeIdentifier
        self.runtimeName = runtimeName
        self.productFamily = productFamily
        self.state = state
        self.ownerXcodeURL = ownerXcodeURL
        self.catalogXcodeURL = catalogXcodeURL
        self.deviceSetPath = deviceSetPath
        self.modelIdentifier = modelIdentifier
        self.deviceTypeIdentifier = deviceTypeIdentifier
        self.isAvailable = isAvailable
        self.lastUsedAt = lastUsedAt
        self.lastBootDate = lastBootDate
        self.createdAt = createdAt
        self.simulatorCapabilities = capabilities
        self.pairIdentifiers = pairIdentifiers
        self.activePairedDeviceID = activePairedDeviceID
        self.coreDevice = coreDevice
    }
}

extension SimulatorHostDevice {
    package func pairedSimulators(in inventory: [InventoryDevice]) -> [SimulatorHostDevice] {
        inventory.compactMap { item in
            guard case .simulator(let candidate) = item,
                candidate.identifier != identifier,
                candidate.deviceSetPath == deviceSetPath,
                !candidate.pairIdentifiers.isDisjoint(with: pairIdentifiers)
            else { return nil }
            return candidate
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.identifier < $1.identifier : order == .orderedAscending
        }
    }

    package func watchToUnpair(with partner: SimulatorHostDevice) -> SimulatorHostDevice? {
        if productFamily == "Apple Watch" { return self }
        if partner.productFamily == "Apple Watch" { return partner }
        return nil
    }
}

package struct SimulatorHostFailure: Error, LocalizedError, Sendable {
    package enum Kind: Sendable, Equatable { case preferencesChanged, unavailableXcode, launchFailed, partialSuccess, operationFailed }
    package let kind: Kind
    package let technicalDetails: String
    package let failureReason: String?
    private let underlyingRecoverySuggestion: String?

    package var errorDescription: String? {
        switch kind {
        case .preferencesChanged: "The simulator routing settings could not be applied."
        case .unavailableXcode: "Xcode cannot be used with NeoSimulator."
        case .launchFailed: "The simulator display could not be opened."
        case .partialSuccess: "Simulator settings changed, but the display could not be opened."
        case .operationFailed: "The simulator operation could not be completed."
        }
    }
    package var recoverySuggestion: String? {
        if let underlyingRecoverySuggestion { return underlyingRecoverySuggestion }
        return switch kind {
        case .preferencesChanged:
            "Try the operation again. If it keeps failing, close other apps that change Xcode’s simulator routing settings, then try again."
        case .unavailableXcode: "Open Xcode 27 or later and finish installing its developer tools, then try again."
        case .launchFailed: "Try View Screen again, or select the display app in Settings."
        case .partialSuccess: "Try View Screen again, or select the display app in Settings."
        case .operationFailed: "Try again and review the diagnostic details if the problem continues."
        }
    }
    package init(_ error: any Error) {
        failureReason = (error as? any LocalizedError)?.failureReason
        underlyingRecoverySuggestion = (error as? any LocalizedError)?.recoverySuggestion
        let identifier = (error as? any IdentifiedFailure)?.identifier ?? ""
        technicalDetails = identifier.isEmpty ? error.localizedDescription : "\(identifier): \(error.localizedDescription)"
        if ["preference-conflict", "ambiguous-intermediate", "inconsistent-preferences"].contains(identifier) || identifier.hasSuffix("-host-invalidated") {
            kind = .preferencesChanged
        } else if identifier.hasSuffix("-partial-success") {
            kind = .partialSuccess
        } else if identifier == "unsupported-xcode" || identifier == "xcode-bundle" {
            kind = .unavailableXcode
        } else if identifier.contains("launch") || identifier.contains("runtime") || identifier.contains("startup") {
            kind = .launchFailed
        } else {
            kind = .operationFailed
        }
    }
}

package enum SimulatorDeviceCatalog {
    @concurrent
    package static func read(xcodeURL: URL, deviceSetPath: String? = nil, includeUnavailable: Bool = false,
                             catalogXcodeURL: URL? = nil) async throws -> [SimulatorHostDevice] {
        let set = try await SimulatorDeviceSet.load(xcodeURL: xcodeURL, path: deviceSetPath)
        return devices(in: try await set.inventory(), deviceSetPath: deviceSetPath,
                       includeUnavailable: includeUnavailable, catalogXcodeURL: catalogXcodeURL)
    }

    package static func devices(in snapshot: SimulatorInventorySnapshot, deviceSetPath: String? = nil,
                                includeUnavailable: Bool = false, catalogXcodeURL: URL? = nil) -> [SimulatorHostDevice] {
        let supportedFamilies: Set<String> = ["iPhone", "iPad", "Apple TV", "Apple Watch", "Apple Vision"]
        return snapshot.devices.compactMap { device in
            let supported = supportedFamilies.contains(device.productFamily)
            guard includeUnavailable || (device.isAvailable && supported) else { return nil }
            let pairs = snapshot.pairs.filter { $0.watch == device.identifier || $0.phone == device.identifier }
            return SimulatorHostDevice(identifier: device.identifier, name: device.name,
                descriptiveName: "\(device.name) — \(device.runtimeName)",
                runtimeIdentifier: device.runtimeIdentifier, runtimeName: device.runtimeName,
                productFamily: supported ? device.productFamily : "", state: device.state,
                catalogXcodeURL: device.isAvailable ? catalogXcodeURL : nil, deviceSetPath: deviceSetPath,
                modelIdentifier: supported ? device.modelIdentifier : nil, deviceTypeIdentifier: device.deviceTypeIdentifier,
                isAvailable: device.isAvailable, lastUsedAt: device.lastUsedAt,
                createdAt: device.dataPath.flatMap { path in
                    try? URL(filePath: path).deletingLastPathComponent().resourceValues(forKeys: [.creationDateKey]).creationDate
                }, pairIdentifiers: Set(pairs.map(\.identifier)),
                activePairedDeviceID: pairs.first(where: \.isActive).map {
                    .simulator(udid: $0.watch == device.identifier ? $0.phone : $0.watch, deviceSetPath: deviceSetPath)
                })
        }.sorted(by: orderedBefore)
    }

    private struct Catalog: Decodable {
        struct Runtime: Decodable {
            let identifier: String
            let name: String
            let isAvailable: Bool
        }
        struct Device: Decodable {
            let udid: String
            let deviceTypeIdentifier: String
            let name: String
            let state: String
            let isAvailable: Bool
            let lastUsedAt: String?
            let dataPath: String?
        }
        struct DeviceType: Decodable {
            let identifier: String
            let productFamily: String
            let modelIdentifier: String?
        }
        let devicetypes: [DeviceType]
        let runtimes: [Runtime]
        let devices: [String: [Device]]
        struct Pair: Decodable {
            struct Member: Decodable { let udid: String }
            let watch: Member
            let phone: Member
            let state: String?

            var isActive: Bool { state == "(active, connected)" || state == "(active, disconnected)" }
        }
        let pairs: [String: Pair]?
    }

    /// A failed testing catalog leaves the normal devices available. Cancellation ends the read instead,
    /// because the testing devices did not go away.
    package nonisolated(nonsending) static func appendingTestingDevices(
        to devices: [SimulatorHostDevice], readTesting: () async throws -> [SimulatorHostDevice], onFailure: (any Error) -> Void
    ) async throws -> [SimulatorHostDevice] {
        do { return devices + (try await readTesting()) }
        catch is CancellationError { throw CancellationError() }
        catch { onFailure(error); return devices }
    }

    package static func decode(_ data: Data, deviceSetPath: String? = nil, includeUnavailable: Bool = false,
                       catalogXcodeURL: URL? = nil) throws -> [SimulatorHostDevice] {
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        let supportedFamilies: Set<String> = ["iPhone", "iPad", "Apple TV", "Apple Watch", "Apple Vision"]
        let supportedTypes = Dictionary(uniqueKeysWithValues: catalog.devicetypes.filter { supportedFamilies.contains($0.productFamily) }.map { ($0.identifier, $0) })
        // Multiple installed builds can share a runtime identifier.
        let runtimes = Dictionary(catalog.runtimes.map { ($0.identifier, $0) }, uniquingKeysWith: { first, next in
            !first.isAvailable && next.isAvailable ? next : first
        })
        return catalog.devices.flatMap { runtimeIdentifier, devices in
            let runtime = runtimes[runtimeIdentifier]
            return devices.compactMap { device -> SimulatorHostDevice? in
                let available = device.isAvailable && runtime?.isAvailable == true
                let type = supportedTypes[device.deviceTypeIdentifier]
                guard includeUnavailable || (available && type != nil) else { return nil }
                let runtimeName = runtime?.name ?? runtimeIdentifier
                let lastUsedAt = device.lastUsedAt.flatMap { value in
                    (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                        ?? (try? Date.ISO8601FormatStyle().parse(value))
                }
                return SimulatorHostDevice(
                    identifier: device.udid,
                    name: device.name,
                    descriptiveName: "\(device.name) — \(runtimeName)",
                    runtimeIdentifier: runtimeIdentifier,
                    runtimeName: runtimeName,
                    productFamily: type?.productFamily ?? "",
                    state: device.state,
                    catalogXcodeURL: available ? catalogXcodeURL : nil,
                    deviceSetPath: deviceSetPath,
                    modelIdentifier: type?.modelIdentifier,
                    deviceTypeIdentifier: device.deviceTypeIdentifier,
                    isAvailable: available,
                    lastUsedAt: lastUsedAt,
                    createdAt: device.dataPath.flatMap { path in
                        try? URL(filePath: path).deletingLastPathComponent()
                            .resourceValues(forKeys: [.creationDateKey]).creationDate
                    },
                    pairIdentifiers: Set((catalog.pairs ?? [:]).compactMap { pairID, pair in
                        pair.watch.udid == device.udid || pair.phone.udid == device.udid ? pairID : nil
                    }),
                    activePairedDeviceID: (catalog.pairs ?? [:]).values.first(where: {
                        $0.isActive && ($0.watch.udid == device.udid || $0.phone.udid == device.udid)
                    }).map { pair in
                        .simulator(udid: pair.watch.udid == device.udid ? pair.phone.udid : pair.watch.udid,
                                   deviceSetPath: deviceSetPath)
                    }
                )
            }
        }.sorted(by: orderedBefore)
    }

    private static func orderedBefore(_ lhs: SimulatorHostDevice, _ rhs: SimulatorHostDevice) -> Bool {
        let order = lhs.runtimeName.compare(rhs.runtimeName, options: .numeric)
        return order == .orderedSame
            ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            : order == .orderedDescending
    }
}

package enum SimulatorDeviceSets {
    package static func testingPath() -> String? {
        let renderer = UserDefaults(suiteName: ToolConstants.neoHostBundleIdentifier)
        let manager = ToolConstants.managerDefaults
        return testingPath(showTesting: renderer?.object(forKey: "ShowTestingDevices") as? Bool ?? manager?.object(forKey: "ShowTestingDevices") as? Bool ?? true,
                           customPath: renderer?.string(forKey: "TestingDeviceSetPath") ?? manager?.string(forKey: "TestingDeviceSetPath"))
    }

    package static func testingPath(showTesting: Bool, customPath: String?, homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        guard showTesting else { return nil }
        let path = customPath.map { NSString(string: $0).expandingTildeInPath }
            ?? homeURL.appendingPathComponent("Library/Developer/XCTestDevices").path
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard url != homeURL.appendingPathComponent("Library/Developer/CoreSimulator/Devices").resolvingSymlinksInPath().standardizedFileURL else { return nil }
        return url.path
    }
}

extension InventoryDevice {
    package var canInspectSettings: Bool {
        switch self {
        case .simulator(let device): device.isAvailable && device.state == "Booted"
        case .remote(let device): device.isAvailable
        }
    }

    package var serviceProductFamily: String {
        if case .simulator(let device) = self { return device.productFamily }
        return ""
    }

    /// launchd can be read only inside a booted simulator; physical devices and VMs keep their services.
    package var canInspectBackgroundServices: Bool {
        guard case .simulator(let device) = self else { return false }
        return device.isAvailable && device.state == "Booted"
    }

    package func supports(coreDeviceFeature feature: String) -> Bool {
        capabilities.contains("com.apple.coredevice.feature." + feature)
    }

    /// Whether an application installer can target the device in this snapshot.
    package var canInstallApplications: Bool {
        switch self {
        case .simulator: canInspectSettings
        case .remote: supports(coreDeviceFeature: "installapp")
        }
    }

    /// Advertised support in this inventory snapshot; a subsequent request can reconnect
    /// a device and discover capabilities that were absent from the snapshot.
    package var canDownloadReports: Bool {
        if case .remote = self { supports(coreDeviceFeature: "transferFiles") } else { false }
    }

    /// Whether the device can answer for `group`, one group of ``DeviceStateGroups/inspection``. What a device can never
    /// answer is unsupported; a device that has yet to start or connect might answer later.
    package func inspectionSupport(of group: DeviceStateGroups) -> DeviceInspectionSupport {
        let feature: String
        switch group {
        case .applications: feature = "streamapplist"
        case .configurationProfiles: feature = "configurationprofiles"
        case .provisioningProfiles: feature = "provisioningprofiles"
        case .reports: feature = "listFiles"
        default: return .available
        }
        if case .simulator(let simulator) = self {
            switch group {
            case .reports: return .unsupported
            case .applications: return canInspectSettings ? .available : .notNow
            default: if simulator.deviceSetPath != nil { return .unsupported }
            }
        }
        guard canInspectSettings else { return .notNow }
        if supports(coreDeviceFeature: feature) { return .available }
        // A device lists only some of what it can do until it connects.
        if case .remote(let device) = self, device.connectionState != "connected" { return .notNow }
        return .unsupported
    }
}
