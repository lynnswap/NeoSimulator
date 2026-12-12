import ABIBridge
import Foundation

@MainActor
package enum CoreDeviceInventory {
    package static func read() async throws -> [CoreDeviceInventoryRecord] {
        try await CoreDeviceRuntime.initializeDeviceManager()
        let manager = try await CoreDeviceRuntime.deviceManagerIncludingSimulators()
        return try await ABIRuntime.shared.prepare { runtime in
            let type = try await runtime.resolve(.swift(.type("CoreDevice.DeviceManager")))
            let devices = try await type.resolve(.swift(.getter("devices", as: (() -> [UUID: NativeSwiftValue]).self)))
            try Task.checkCancellation()
            let read = try await prepareRecordReader(runtime: runtime)
            try Task.checkCancellation()
            return try unsafe devices.unsafeInvoke(on: manager).sorted { $0.key.uuidString < $1.key.uuidString }.map {
                try read($0.key, $0.value)
            }
        }
    }

    static func prepareRecordReader(runtime: ABIRuntime) async throws -> @MainActor (UUID, Any) throws -> CoreDeviceInventoryRecord {
        func resolve(_ name: String) async throws -> NativeSwiftType {
            try await runtime.resolve(.swift(.type(name)))
        }
        func resolveIfPresent(_ name: String) async throws -> NativeSwiftType? {
            do { return try await resolve(name) }
            catch ABIResolutionError.declarationNotFound { return nil }
        }

        let remote = try await resolve("CoreDevice.RemoteDevice")
        let info = try await resolve("CoreDeviceProtocols.DeviceInfo")
        let capability = try await resolve("CoreDevice.Capability")
        let reality = try await resolve("CoreDevice.DeviceReality")
        let fidelity = try await resolveIfPresent("CoreDeviceUtilities.DeviceFidelity")
        let cpu = try await resolve("CoreDevice.CPUType")
        let osPlatform = try await resolveIfPresent("CoreDeviceUtilities.OSPlatform")
        let platform = if let osPlatform { osPlatform } else { try await resolve("CoreDeviceProtocols.DevicePlatform") }
        let versions = try await resolve("CoreDevice.OSBuildVersions")
        let build = try await resolve("CoreDevice.BuildUpdate")
        let version = try await resolve("CoreDevice.VersionNumber")
        let extra = try await resolve("CoreDevice.VersionNumber.ExtraInfo")
        let train = try await resolve("CoreDevice.TrainProgram")
        let state = try await resolve("CoreDeviceProtocols.DeviceState")
        let pairing = try await resolve("CoreDevice.PairingState")
        let transport = try await resolve("CoreDevice.TransportType")
        let boot = try await resolve("CoreDeviceProtocols.BootState")
        let preparedness = try await resolve("CoreDevice.DevicePreparedness")
        let visibility = try await resolve("CoreDevice.DeviceVisibilityClass")
        let descriptorOfFidelity: NativeSwiftType? = if let fidelity {
            try await runtime.resolve(.swift(.type("CoreDevice.DeviceInfoFieldDescriptor", genericArguments: [.type(fidelity)])))
        } else { nil }
        let descriptorOfPreparedness = try await runtime.resolve(.swift(.type("CoreDevice.DeviceInfoFieldDescriptor", genericArguments: [.type(preparedness)])))
        let descriptorOfState = try await runtime.resolve(.swift(.type("CoreDevice.DeviceInfoFieldDescriptor", genericArguments: [.type(state)])))
        let descriptorOfPairing = try await runtime.resolve(.swift(.type("CoreDevice.DeviceInfoFieldDescriptor", genericArguments: [.type(pairing)])))
        // These value declarations use indirect storage at the framework boundary, including their getters' self.
        let valueTypes = [info, capability, reality, cpu, platform, versions,
            build, version, extra, train, state, pairing, transport, boot, preparedness, visibility,
            descriptorOfPreparedness, descriptorOfState, descriptorOfPairing] + [fidelity, descriptorOfFidelity].compactMap { $0 }
        let abis = try Dictionary(uniqueKeysWithValues: valueTypes.map { ($0, try NativeType.opaque(named: $0.name)) })
        func getter<T>(_ owner: NativeSwiftType, _ name: String, _ type: T.Type) async throws -> NativeSwiftMethod<() -> T> {
            try await owner.resolve(.swift(.getter(name, as: (() -> T).self,
                valueABIs: abis, receiverABI: owner == remote ? nil : abis[owner])))
        }
        // DeviceFidelity and OSPlatform expose their stable names as identifier in CoreDeviceUtilities 699.4.
        func identifierGetter(_ type: NativeSwiftType) async throws -> NativeSwiftMethod<() -> String> {
            do { return try await getter(type, "identifier", String.self) }
            catch ABIResolutionError.declarationNotFound { return try await getter(type, "rawValue", String.self) }
        }
        func field(_ name: String, _ value: NativeSwiftType, _ descriptor: NativeSwiftType) async throws
            -> (NativeSwiftValue, NativeSwiftMethod<(NativeSwiftValue) -> NativeSwiftValue?>)
        {
            let field = try await descriptor.resolve(.swift(.staticGetter(name, as: (() -> NativeSwiftValue).self, valueABIs: abis)))
            let subscriptGet = try await info.resolve(.swift(.getter("subscript", as: ((NativeSwiftValue) -> NativeSwiftValue?).self,
                genericArguments: [.type(value)], valueABIs: abis)))
            return (try unsafe field.unsafeInvoke(), subscriptGet)
        }
        // The convenience getters for state, pairing and preparedness supply defaults; inventory preserves absent fields.
        let readFidelity: (@MainActor (NativeSwiftValue) throws -> String?)?
        if let fidelity, let descriptorOfFidelity {
            let (descriptor, value) = try await field("fidelity", fidelity, descriptorOfFidelity)
            let readIdentifier = try await identifierGetter(fidelity)
            readFidelity = { info in
                try unsafe value.unsafeInvoke(on: info, descriptor).map { try unsafe readIdentifier.unsafeInvoke(on: $0) }
            }
        } else { readFidelity = nil }
        let (preparednessField, preparednessValue) = try await field("preparednessState", preparedness, descriptorOfPreparedness)
        let (stateField, stateValue) = try await field("state", state, descriptorOfState)
        let (pairingField, pairingValue) = try await field("pairingState", pairing, descriptorOfPairing)
        let readInfo = try await getter(remote, "deviceInfo", NativeSwiftValue.self)
        let readCapabilities = try await getter(remote, "capabilities", [NativeSwiftValue].self)
        let readFeature = try await getter(capability, "featureIdentifier", String.self)
        let readName = try await getter(info, "name", String?.self)
        let readUDID = try await getter(info, "udid", String?.self)
        let product = try await getter(info, "productType", String?.self)
        let model = try await getter(info, "marketingName", String?.self)
        let readReality = try await getter(info, "reality", NativeSwiftValue?.self)
        let readCPU = try await getter(info, "cpuType", NativeSwiftValue?.self)
        let cpuType = try await getter(cpu, "type", Int32.self)
        let cpuSubtype = try await getter(cpu, "subType", Int32.self)
        let (readPlatform, platformText) = if let osPlatform {
            (try await getter(info, "osPlatform", NativeSwiftValue?.self), try await identifierGetter(osPlatform))
        } else {
            // The older devicectl formats DevicePlatform using jsonValue.
            (try await getter(info, "platform", NativeSwiftValue?.self), try await getter(platform, "jsonValue", String.self))
        }
        let readVersion = try await getter(info, "osVersionNumber", NativeSwiftValue?.self)
        let readBuilds = try await getter(info, "osBuildVersions", NativeSwiftValue?.self)
        let readBuildUpdate = try await getter(info, "osBuildUpdate", NativeSwiftValue?.self)
        let readBuild = try await getter(versions, "buildVersion", NativeSwiftValue.self)
        let buildName = try await getter(build, "name", String.self)
        let buildTrain = try await getter(build, "trainProgram", NativeSwiftValue?.self)
        let buildRevision = try await getter(build, "revisionVersion", NativeSwiftValue.self)
        let buildFactory = try await getter(build, "factoryIdentifier", UInt?.self)
        let versionText = try await getter(version, "stringValue", String.self)
        let versionComponents = try await getter(version, "components", [UInt].self)
        let versionExtra = try await getter(version, "extraInfo", NativeSwiftValue?.self)
        let extraText = try await getter(extra, "versionExtraString", String.self)
        let readTransport = try await getter(info, "transportType", NativeSwiftValue?.self)
        let readBoot = try await getter(info, "bootState", NativeSwiftValue?.self)
        let preparedRaw = try await getter(preparedness, "rawValue", Int.self)
        let readDate = try await getter(info, "lastConnectionDate", Date?.self)
        let readVisibility = try await getter(info, "visibilityClass", NativeSwiftValue.self)
        let realityRaw = try await getter(reality, "rawValue", String.self)
        let trainRaw = try await getter(train, "rawValue", String.self)
        let stateRaw = try await getter(state, "rawValue", String.self)
        let pairingRaw = try await getter(pairing, "rawValue", String.self)
        let transportRaw = try await getter(transport, "rawValue", String.self)
        let bootRaw = try await getter(boot, "rawValue", String.self)
        let visibilityRaw = try await getter(visibility, "rawValue", String.self)
        return { identifier, device in
            try Task.checkCancellation()
            let info = try unsafe readInfo.unsafeInvoke(on: device)
            let reportedName = try unsafe readName.unsafeInvoke(on: info)
            let modelName = try unsafe model.unsafeInvoke(on: info)
            let modelIdentifier = try unsafe product.unsafeInvoke(on: info)
            let rawFidelity = try readFidelity?(info)
                ?? (try unsafe readReality.unsafeInvoke(on: info).map { try unsafe realityRaw.unsafeInvoke(on: $0) })
            let buildUpdate = try unsafe readBuildUpdate.unsafeInvoke(on: info).flatMap { update in
                let revision = try unsafe buildRevision.unsafeInvoke(on: update)
                return CoreDeviceBuildUpdate(
                    trainProgram: try unsafe buildTrain.unsafeInvoke(on: update).map { try unsafe trainRaw.unsafeInvoke(on: $0) },
                    revisionComponents: try unsafe versionComponents.unsafeInvoke(on: revision),
                    revisionExtraString: try unsafe versionExtra.unsafeInvoke(on: revision).map { try unsafe extraText.unsafeInvoke(on: $0) },
                    factoryIdentifier: try unsafe buildFactory.unsafeInvoke(on: update)
                )
            }
            return try unsafe CoreDeviceInventoryRecord(
                identifier: identifier.uuidString, udid: readUDID.unsafeInvoke(on: info), reality: rawFidelity ?? "unknown",
                reportedName: reportedName,
                modelIdentifier: modelIdentifier, modelName: modelName,
                cpuType: readCPU.unsafeInvoke(on: info).map {
                    .init(type: try unsafe cpuType.unsafeInvoke(on: $0), subtype: try unsafe cpuSubtype.unsafeInvoke(on: $0))
                },
                platform: readPlatform.unsafeInvoke(on: info).map { try unsafe platformText.unsafeInvoke(on: $0) },
                osVersion: readVersion.unsafeInvoke(on: info).map { try unsafe versionText.unsafeInvoke(on: $0) },
                osBuild: readBuilds.unsafeInvoke(on: info).map { try unsafe buildName.unsafeInvoke(on: readBuild.unsafeInvoke(on: $0)) },
                osBuildUpdate: buildUpdate,
                connectionState: stateValue.unsafeInvoke(on: info, stateField).map { try unsafe stateRaw.unsafeInvoke(on: $0) },
                pairingState: pairingValue.unsafeInvoke(on: info, pairingField).map { try unsafe pairingRaw.unsafeInvoke(on: $0) },
                transportType: readTransport.unsafeInvoke(on: info).map { try unsafe transportRaw.unsafeInvoke(on: $0) },
                bootState: readBoot.unsafeInvoke(on: info).map { try unsafe bootRaw.unsafeInvoke(on: $0) },
                preparednessState: preparednessValue.unsafeInvoke(on: info, preparednessField).map { try unsafe preparedRaw.unsafeInvoke(on: $0) },
                capabilities: Set(readCapabilities.unsafeInvoke(on: device).map { try unsafe readFeature.unsafeInvoke(on: $0) }),
                lastConnectedAt: readDate.unsafeInvoke(on: info),
                visibilityClass: visibilityRaw.unsafeInvoke(on: readVisibility.unsafeInvoke(on: info))
            )
        }
    }
}
