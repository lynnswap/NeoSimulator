import ABIBridge
import Darwin
import Foundation
import NeoSimulatorNative
import ObjectiveC
import Synchronization
import XPC

/// Prepared CoreSimulator messages, callable only on device or device-set workers because
/// they block on native queues and services. NSError outputs and Objective-C exceptions
/// become Swift errors. Sharing this immutable table avoids copying its prepared bindings
/// into each call's stack frame on the smaller device workers.
package final class CoreSimulatorInterface: @unchecked Sendable {
    @MainActor private static var preparation: Task<CoreSimulatorInterface, any Error>?

    /// Loads CoreSimulator and prepares its messages, which neither selects nor loads a UI toolkit.
    /// The process's classes share one preparation; each device set still owns its own service context.
    @MainActor
    package static func load() async throws -> CoreSimulatorInterface {
        try Task.checkCancellation()
        if let preparation { return try await CoreDeviceRuntime.preparedValue(of: preparation) }
        let task = Task {
            do {
                try await CoreDeviceRuntime.loading("simulator-runtime") { try await NativeFrameworks.loadCoreSimulator() }
                return try await ABIRuntime.shared.prepare { try await CoreSimulatorInterface(runtime: $0) }
            } catch {
                preparation = nil
                throw error
            }
        }
        preparation = task
        return try await CoreDeviceRuntime.preparedValue(of: task)
    }

    let serviceClass: AnyClass
    let sharedContext: NativeObjCMethod<AnyObject, String>
    let defaultDeviceSet: NativeObjCMethod<AnyObject>
    /// An independent context with its own connection to CoreSimulatorService. Connection type 0 is what
    /// `sharedServiceContextForDeveloperDir:error:` passes.
    fileprivate let makeContext: NativeObjCMethod<AnyObject, String, Int>
    fileprivate let serviceConnection: NativeObjCMethod<AnyObject?>
    fileprivate let setConnectionEndHandler: NativeObjCMethod<Void, ConnectionEndHandler?>
    fileprivate let profileMonitor: NativeObjCMethod<AnyObject?>
    fileprivate let profileMonitorQueue: NativeObjCMethod<DispatchQueue>
    fileprivate let parentMonitorSources: NativeObjCMethod<[DispatchSource]>
    fileprivate let leafMonitorSources: NativeObjCMethod<[DispatchSource]>
    fileprivate let setServiceContext: NativeObjCMethod<Void, AnyObject?>
    fileprivate let devicePairsByUUID: NativeObjCMethod<NSDictionary>
    fileprivate let removeDevice: NativeObjCMethod<Void, AnyObject>
    fileprivate let removeDevicePair: NativeObjCMethod<Void, AnyObject>
    fileprivate let deviceSetWithPath: NativeObjCMethod<AnyObject, String>
    fileprivate let setPath: NativeObjCMethod<String?>
    fileprivate let supportedDeviceTypes: NativeObjCMethod<[AnyObject]>
    fileprivate let supportedRuntimes: NativeObjCMethod<[AnyObject]>
    fileprivate let availableDevices: NativeObjCMethod<[AnyObject]>
    fileprivate let devicesByUDID: NativeObjCMethod<NSDictionary>
    fileprivate let registerHandler: NativeObjCMethod<UInt64, DispatchQueue, NotificationHandler>
    fileprivate let unregisterHandler: NativeObjCMethod<Void, UInt64>
    fileprivate let name: NativeObjCMethod<String?>
    fileprivate let descriptiveName: NativeObjCMethod<String?>
    fileprivate let identifier: NativeObjCMethod<NSUUID?>
    fileprivate let deviceRuntimeIdentifier: NativeObjCMethod<String?>
    fileprivate let deviceRuntime: NativeObjCMethod<AnyObject?>
    fileprivate let deviceType: NativeObjCMethod<AnyObject?>
    /// What a device's own worker sends.
    fileprivate let guest: GuestMessages
    fileprivate let logPath: NativeObjCMethod<String?>
    fileprivate let memoryWarningFilePath: NativeObjCMethod<String?>
    fileprivate let dataPath: NativeObjCMethod<String?>
    fileprivate let runtimeName: NativeObjCMethod<String?>
    fileprivate let runtimeIdentifier: NativeObjCMethod<String?>
    fileprivate let systemRuntime: NativeObjCMethod<AnyObject?, String>
    fileprivate let runtimeBuildVersion: NativeObjCMethod<String?>
    fileprivate let runtimeAvailable: NativeObjCMethod<Bool>
    fileprivate let runtimeSupportsDeviceType: NativeObjCMethod<Bool, AnyObject>
    fileprivate let runtimeVersion: NativeObjCMethod<UInt32>
    fileprivate let productFamily: NativeObjCMethod<Int32>
    fileprivate let deviceTypeName: NativeObjCMethod<String?>
    fileprivate let chromeIdentifier: NativeObjCMethod<String?>
    fileprivate let framebufferMaskURL: NativeObjCMethod<NSURL?>
    fileprivate let deviceTypeCapabilities: NativeObjCMethod<NSDictionary?>
    fileprivate let deviceTypeIdentifier: NativeObjCMethod<String?>
    fileprivate let inventory: InventoryMessages
    fileprivate let mainScreenDPI: NativeObjCMethod<CGSize>
    fileprivate let mainScreenScale: NativeObjCMethod<Float>
    fileprivate let userInterfaceIdentifier: NativeObjCMethod<String?>
    fileprivate let devicePairClass: AnyClass
    /// CoreSimulator pairing validation takes the watch type/runtime before the phone.
    fileprivate let testPossiblePairing: NativeObjCMethod<Void, AnyObject, AnyObject, AnyObject, AnyObject>

    package typealias NotificationHandler = @convention(block) (NSDictionary) -> Void
    package typealias CloudSyncCompletion = @convention(block) (NSError?) -> Void
    package typealias ConnectionEndHandler = @convention(block) (NSString?) -> Void

    @MainActor
    package init(runtime: ABIRuntime) async throws {
        func requireClass(_ name: String) throws -> AnyClass {
            guard let type = NSClassFromString(name) else {
                throw DeviceIOError.unavailable("simulator-runtime", "Required private class \(name) is unavailable")
            }
            return type
        }
        serviceClass = try requireClass("SimServiceContext")
        let deviceSet: AnyClass = try requireClass("SimDeviceSet")
        let device: AnyClass = try requireClass("SimDevice")
        let simRuntime: AnyClass = try requireClass("SimRuntime")
        let simDeviceType: AnyClass = try requireClass("SimDeviceType")
        sharedContext = try await runtime.resolve(
            .objc(.method("sharedServiceContextForDeveloperDir:error:", as: ((String) throws -> AnyObject).self)),
            on: serviceClass, classMethod: true)
        defaultDeviceSet = try await runtime.resolve(
            .objc(.method("defaultDeviceSetWithError:", as: (() throws -> AnyObject).self)),
            on: serviceClass)
        makeContext = try await runtime.resolve(
            .objc(.method("initWithDeveloperDir:connectionType:error:", as: ((String, Int) throws -> AnyObject).self)),
            on: serviceClass)
        serviceConnection = try await runtime.resolve(
            .objc(.method("serviceConnection", as: (() -> AnyObject?).self)), on: serviceClass)
        setConnectionEndHandler = try await runtime.resolve(
            .objc(.method("setConnectionInvalidationHandler:", as: ((ConnectionEndHandler?) -> Void).self)),
            on: serviceClass)
        profileMonitor = try await runtime.resolve(
            .objc(.method("profileMonitor", as: (() -> AnyObject?).self)), on: serviceClass)
        let monitor = try requireClass("SimProfilesPathMonitor")
        profileMonitorQueue = try await runtime.resolve(
            .objc(.method("monitorQueue", as: (() -> DispatchQueue).self)), on: monitor)
        parentMonitorSources = try await runtime.resolve(
            .objc(.method("parentMonitorSources", as: (() -> [DispatchSource]).self)), on: monitor)
        leafMonitorSources = try await runtime.resolve(
            .objc(.method("leafMonitorSources", as: (() -> [DispatchSource]).self)), on: monitor)
        setServiceContext = try await runtime.resolve(
            .objc(.method("setServiceContext:", as: ((AnyObject?) -> Void).self)), on: deviceSet)
        devicePairsByUUID = try await runtime.resolve(
            .objc(.method("devicePairsByUUID", as: (() -> NSDictionary).self)), on: deviceSet)
        removeDevice = try await runtime.resolve(
            .objc(.method("removeDeviceAsync:", as: ((AnyObject) -> Void).self)), on: deviceSet)
        removeDevicePair = try await runtime.resolve(
            .objc(.method("removeDevicePairAsync:", as: ((AnyObject) -> Void).self)), on: deviceSet)
        deviceSetWithPath = try await runtime.resolve(
            .objc(.method("deviceSetWithPath:error:", as: ((String) throws -> AnyObject).self)),
            on: serviceClass)
        setPath = try await runtime.resolve(.objc(.method("setPath", as: (() -> String?).self)), on: deviceSet)
        supportedDeviceTypes = try await runtime.resolve(
            .objc(.method("supportedDeviceTypes", as: (() -> [AnyObject]).self)),
            on: serviceClass)
        supportedRuntimes = try await runtime.resolve(
            .objc(.method("supportedRuntimes", as: (() -> [AnyObject]).self)),
            on: serviceClass)
        availableDevices = try await runtime.resolve(
            .objc(.method("availableDevices", as: (() -> [AnyObject]).self)),
            on: deviceSet)
        devicesByUDID = try await runtime.resolve(
            .objc(.method("devicesByUDID", as: (() -> NSDictionary).self)), on: deviceSet)
        registerHandler = try await runtime.resolve(
            .objc(.method("registerNotificationHandlerOnQueue:handler:",
                as: ((DispatchQueue, @escaping NotificationHandler) -> UInt64).self)),
            on: deviceSet)
        unregisterHandler = try await runtime.resolve(
            .objc(.method("unregisterNotificationHandler:error:", as: ((UInt64) throws -> Void).self)),
            on: deviceSet)
        name = try await runtime.resolve(.objc(.method("name", as: (() -> String?).self)), on: device)
        descriptiveName = try await runtime.resolve(
            .objc(.method("descriptiveName", as: (() -> String?).self)),
            on: device)
        identifier = try await runtime.resolve(.objc(.method("UDID", as: (() -> NSUUID?).self)), on: device)
        deviceRuntimeIdentifier = try await runtime.resolve(
            .objc(.method("runtimeIdentifier", as: (() -> String?).self)),
            on: device)
        deviceRuntime = try await runtime.resolve(
            .objc(.method("runtime", as: (() -> AnyObject?).self)),
            on: device)
        deviceType = try await runtime.resolve(
            .objc(.method("deviceType", as: (() -> AnyObject?).self)),
            on: device)
        guest = try await GuestMessages(runtime: runtime, device: device, bootInfo: try requireClass("SimDeviceBootInfo"))
        logPath = try await runtime.resolve(.objc(.method("logPath", as: (() -> String?).self)), on: device)
        memoryWarningFilePath = try await runtime.resolve(
            .objc(.method("memoryWarningFilePath", as: (() -> String?).self)),
            on: device)
        dataPath = try await runtime.resolve(.objc(.method("dataPath", as: (() -> String?).self)), on: device)
        runtimeName = try await runtime.resolve(
            .objc(.method("name", as: (() -> String?).self)),
            on: simRuntime)
        runtimeIdentifier = try await runtime.resolve(
            .objc(.method("identifier", as: (() -> String?).self)),
            on: simRuntime)
        systemRuntime = try await runtime.resolve(
            .objc(.method("_runtimeMatchingSystemPolicyForIdentifier:", as: ((String) -> AnyObject?).self)),
            on: serviceClass)
        runtimeBuildVersion = try await runtime.resolve(
            .objc(.method("buildVersionString", as: (() -> String?).self)),
            on: simRuntime)
        runtimeAvailable = try await runtime.resolve(
            .objc(.method("available", as: (() -> Bool).self)),
            on: simRuntime)
        runtimeSupportsDeviceType = try await runtime.resolve(
            .objc(.method("supportsDeviceType:", as: ((AnyObject) -> Bool).self)),
            on: simRuntime)
        runtimeVersion = try await runtime.resolve(
            .objc(.method("version", as: (() -> UInt32).self)),
            on: simRuntime)
        productFamily = try await runtime.resolve(
            .objc(.method("productFamilyID", as: (() -> Int32).self)),
            on: simDeviceType)
        deviceTypeName = try await runtime.resolve(
            .objc(.method("name", as: (() -> String?).self)),
            on: simDeviceType)
        chromeIdentifier = try await runtime.resolve(
            .objc(.method("chromeIdentifier", as: (() -> String?).self)), on: simDeviceType)
        framebufferMaskURL = try await runtime.resolve(
            .objc(.method("framebufferMaskURL", as: (() -> NSURL?).self)),
            on: simDeviceType)
        deviceTypeCapabilities = try await runtime.resolve(
            .objc(.method("capabilities", as: (() -> NSDictionary?).self)),
            on: simDeviceType)
        deviceTypeIdentifier = try await runtime.resolve(
            .objc(.method("identifier", as: (() -> String?).self)),
            on: simDeviceType)
        inventory = try await InventoryMessages(runtime: runtime, device: device, deviceType: simDeviceType,
            pair: try requireClass("SimDevicePair"))
        mainScreenDPI = try await runtime.resolve(
            .objc(.method("mainScreenDPI", as: (() -> CGSize).self)),
            on: simDeviceType)
        mainScreenScale = try await runtime.resolve(
            .objc(.method("mainScreenScale", as: (() -> Float).self)),
            on: simDeviceType)
        userInterfaceIdentifier = try await runtime.resolve(
            .objc(.method("userInterfaceIdentifier", as: (() -> String?).self)),
            on: simDeviceType)
        devicePairClass = try requireClass("SimDevicePair")
        testPossiblePairing = try await runtime.resolve(
            .objc(.method("testPossiblePairingWithDeviceTypeA:RuntimeA:DeviceTypeB:RuntimeB:error:",
                as: ((AnyObject, AnyObject, AnyObject, AnyObject) throws -> Void).self)),
            on: devicePairClass, classMethod: true)
    }
}

private struct InventoryMessages: @unchecked Sendable {
    let available: NativeObjCMethod<Bool>
    let state: NativeObjCMethod<String?>
    let lastUsedAt: NativeObjCMethod<NSDate?>
    let productFamily: NativeObjCMethod<String?>
    let modelIdentifier: NativeObjCMethod<String?>
    let pairIdentifier: NativeObjCMethod<NSUUID?>
    let watch: NativeObjCMethod<AnyObject?>
    let phone: NativeObjCMethod<AnyObject?>
    let active: NativeObjCMethod<Bool>

    @MainActor
    init(runtime: ABIRuntime, device: AnyClass, deviceType: AnyClass, pair: AnyClass) async throws {
        available = try await runtime.resolve(.objc(.method("available", as: (() -> Bool).self)), on: device)
        state = try await runtime.resolve(.objc(.method("stateString", as: (() -> String?).self)), on: device)
        lastUsedAt = try await runtime.resolve(.objc(.method("lastUsedAt", as: (() -> NSDate?).self)), on: device)
        productFamily = try await runtime.resolve(.objc(.method("productFamily", as: (() -> String?).self)), on: deviceType)
        modelIdentifier = try await runtime.resolve(.objc(.method("modelIdentifier", as: (() -> String?).self)), on: deviceType)
        pairIdentifier = try await runtime.resolve(.objc(.method("UUID", as: (() -> NSUUID?).self)), on: pair)
        watch = try await runtime.resolve(.objc(.method("gizmo", as: (() -> AnyObject?).self)), on: pair)
        phone = try await runtime.resolve(.objc(.method("companion", as: (() -> AnyObject?).self)), on: pair)
        active = try await runtime.resolve(.objc(.method("active", as: (() -> Bool).self)), on: pair)
    }
}

/// Prepared device requests, which may block indefinitely. Send those that CoreSimulatorBridge answers in the guest only
/// from the device's bridge worker, and the rest from its workers.
private struct GuestMessages: @unchecked Sendable {
    typealias CloudSyncCompletion = CoreSimulatorInterface.CloudSyncCompletion
    typealias NotificationHandler = CoreSimulatorInterface.NotificationHandler

    let state: NativeObjCMethod<UInt>
    let lastBootedAt: NativeObjCMethod<NSDate?>
    /// The `SimDeviceBootInfo` that CoreSimulatorService last reported, read from the device's own state.
    let bootStatus: NativeObjCMethod<AnyObject?>
    /// 0 booting, 1 waiting on backboardd, 2 waiting on data migration, 3 data migration failed, 4 waiting on the system
    /// app, and `UInt32.max` finished.
    let bootStatusValue: NativeObjCMethod<UInt32>
    let bootStatusIsTerminal: NativeObjCMethod<Bool>
    let registerHandler: NativeObjCMethod<UInt64, DispatchQueue, NotificationHandler>
    let unregisterHandler: NativeObjCMethod<Void, UInt64>
    let supportsFeature: NativeObjCMethod<Bool, String>
    let interfaceStyle: NativeObjCMethod<Int>
    let setInterfaceStyle: NativeObjCMethod<Void, Int>
    let postDarwinNotification: NativeObjCMethod<Void, String>
    let darwinNotificationState: NativeObjCMethod<Void, UnsafeMutablePointer<UInt64>, String>
    let setDarwinNotificationState: NativeObjCMethod<Void, UInt64, String>
    let contentSizeCategory: NativeObjCMethod<Int>
    let setContentSizeCategory: NativeObjCMethod<Void, Int>
    let increaseContrastMode: NativeObjCMethod<Int>
    let setIncreaseContrast: NativeObjCMethod<Void, Bool>
    let triggerCloudSync: NativeObjCMethod<Void, DispatchQueue, CloudSyncCompletion>
    let caDebugOption: NativeObjCMethod<Bool, UInt32>
    let setCADebugOption: NativeObjCMethod<Void, UInt32, Bool>
    /// Requests the guest's counted CarPlay session through CoreSimulatorBridge.
    let enableCarPlay: NativeObjCMethod<Void, Bool>
    /// Scenario dictionaries with name and localizedName, or nil if unavailable.
    let availableLocationScenarios: NativeObjCMethod<[NSDictionary]?>
    let clearSimulatedLocation: NativeObjCMethod<Void>
    let setLocation: NativeObjCMethod<Void, Double, Double>
    let setLocationScenario: NativeObjCMethod<Void, String>
    /// The private keyboardType parameter is one byte.
    let setHardwareKeyboard: NativeObjCMethod<Void, Bool, UInt8>
    let setKeyboardLanguage: NativeObjCMethod<Void, String>
    /// The lookup:error: return is a Mach port, so its error slot must be passed explicitly.
    let lookup: NativeObjCMethod<UInt32, String, AutoreleasingUnsafeMutablePointer<NSError?>?>
    /// A variable of the guest's environment, or nil if the guest has none of that name. The method's nil is no
    /// failure, so its error slot is passed explicitly, as nil.
    let environmentValue: NativeObjCMethod<String?, String, AutoreleasingUnsafeMutablePointer<NSError?>?>
    /// The accessibility translator's messages, or why this Mac's frameworks do not have them. CoreSimulator links the
    /// translator weakly, so the rest of a device works without it.
    let accessibility: Result<AccessibilityMessages, any Error>

    @MainActor
    init(runtime: ABIRuntime, device: AnyClass, bootInfo: AnyClass) async throws {
        state = try await runtime.resolve(.objc(.method("state", as: (() -> UInt).self)), on: device)
        lastBootedAt = try await runtime.resolve(.objc(.method("lastBootedAt", as: (() -> NSDate?).self)), on: device)
        bootStatus = try await runtime.resolve(.objc(.method("bootStatus", as: (() -> AnyObject?).self)), on: device)
        bootStatusValue = try await runtime.resolve(.objc(.method("status", as: (() -> UInt32).self)), on: bootInfo)
        bootStatusIsTerminal = try await runtime.resolve(
            .objc(.method("isTerminalStatus", as: (() -> Bool).self)), on: bootInfo)
        registerHandler = try await runtime.resolve(
            .objc(.method("registerNotificationHandlerOnQueue:handler:",
                as: ((DispatchQueue, @escaping NotificationHandler) -> UInt64).self)),
            on: device)
        unregisterHandler = try await runtime.resolve(
            .objc(.method("unregisterNotificationHandler:error:", as: ((UInt64) throws -> Void).self)),
            on: device)
        supportsFeature = try await runtime.resolve(
            .objc(.method("supportsFeature:", as: ((String) -> Bool).self)),
            on: device)
        interfaceStyle = try await runtime.resolve(
            .objc(.method("currentUIInterfaceStyle", as: (() -> Int).self)),
            on: device)
        setInterfaceStyle = try await runtime.resolve(
            .objc(.method("setUIInterfaceStyle:error:", as: ((Int) throws -> Void).self)),
            on: device)
        postDarwinNotification = try await runtime.resolve(
            .objc(.method("postDarwinNotification:error:", as: ((String) throws -> Void).self)),
            on: device)
        darwinNotificationState = try await runtime.resolve(
            .objc(.method("darwinNotificationGetState:name:error:",
                as: ((UnsafeMutablePointer<UInt64>, String) throws -> Void).self)),
            on: device)
        setDarwinNotificationState = try await runtime.resolve(
            .objc(.method("darwinNotificationSetState:name:error:", as: ((UInt64, String) throws -> Void).self)),
            on: device)
        contentSizeCategory = try await runtime.resolve(
            .objc(.method("currentContentSizeCategory", as: (() -> Int).self)),
            on: device)
        setContentSizeCategory = try await runtime.resolve(
            .objc(.method("setContentSizeCategory:error:", as: ((Int) throws -> Void).self)),
            on: device)
        increaseContrastMode = try await runtime.resolve(
            .objc(.method("currentIncreaseContrastMode", as: (() -> Int).self)),
            on: device)
        setIncreaseContrast = try await runtime.resolve(
            .objc(.method("setIncreaseContrastEnabled:error:", as: ((Bool) throws -> Void).self)),
            on: device)
        triggerCloudSync = try await runtime.resolve(
            .objc(.method("triggerCloudSyncWithCompletionQueue:completionHandler:",
                as: ((DispatchQueue, @escaping CloudSyncCompletion) -> Void).self)),
            on: device)
        caDebugOption = try await runtime.resolve(
            .objc(.method("getCADebugOption:", as: ((UInt32) -> Bool).self)),
            on: device)
        setCADebugOption = try await runtime.resolve(
            .objc(.method("setCADebugOption:enabled:", as: ((UInt32, Bool) -> Void).self)),
            on: device)
        enableCarPlay = try await runtime.resolve(
            .objc(.method("enableCarPlay:error:", as: ((Bool) throws -> Void).self)),
            on: device)
        availableLocationScenarios = try await runtime.resolve(
            .objc(.method("availableLocationScenarios", as: (() -> [NSDictionary]?).self)),
            on: device)
        clearSimulatedLocation = try await runtime.resolve(
            .objc(.method("clearSimulatedLocationWithError:", as: (() throws -> Void).self)),
            on: device)
        setLocation = try await runtime.resolve(
            .objc(.method("setLocationWithLatitude:andLongitude:error:", as: ((Double, Double) throws -> Void).self)),
            on: device)
        setLocationScenario = try await runtime.resolve(
            .objc(.method("setLocationScenario:error:", as: ((String) throws -> Void).self)),
            on: device)
        setHardwareKeyboard = try await runtime.resolve(
            .objc(.method("setHardwareKeyboardEnabled:keyboardType:error:", as: ((Bool, UInt8) throws -> Void).self)),
            on: device)
        setKeyboardLanguage = try await runtime.resolve(
            .objc(.method("setKeyboardLanguage:error:", as: ((String) throws -> Void).self)),
            on: device)
        lookup = try await runtime.resolve(
            .objc(.method("lookup:error:", as: ((String, AutoreleasingUnsafeMutablePointer<NSError?>?) -> UInt32).self)),
            on: device)
        environmentValue = try await runtime.resolve(
            .objc(.method("getenv:error:", as: ((String, AutoreleasingUnsafeMutablePointer<NSError?>?) -> String?).self)),
            on: device)
        do { accessibility = .success(try await AccessibilityMessages(runtime: runtime, device: device)) }
        catch { accessibility = .failure(error) }
    }
}

/// Prepared messages of AccessibilityPlatformTranslation's requests, which a device's bridge worker sends through
/// CoreSimulatorBridge to the guest's apps.
private struct AccessibilityMessages: @unchecked Sendable {
    typealias Completion = @convention(block) (AnyObject?) -> Void

    private static let answers = DispatchQueue(label: "dev.lynnswap.NeoSimulator.device-accessibility")

    /// `AXPTranslationObject`, which names an element of a guest process.
    let translationClass: NSObject.Type
    let requestClass: AnyClass
    let makeRequest: NativeObjCMethod<AnyObject?, AnyObject?>
    let setRequestType: NativeObjCMethod<Void, UInt64>
    let setAttributeType: NativeObjCMethod<Void, UInt64>
    let setActionType: NativeObjCMethod<Void, UInt64>
    let setClientType: NativeObjCMethod<Void, UInt64>
    let setParameters: NativeObjCMethod<Void, NSDictionary>
    let resultData: NativeObjCMethod<AnyObject?>
    /// The response's error number, which is 0 for none.
    let responseError: NativeObjCMethod<UInt64>
    let processIdentifier: NativeObjCMethod<Int32>
    let objectID: NativeObjCMethod<UInt64>
    let send: NativeObjCMethod<Void, AnyObject, DispatchQueue, Completion>

    @MainActor
    init(runtime: ABIRuntime, device: AnyClass) async throws {
        func requireClass(_ name: String) throws -> AnyClass {
            guard let type = NSClassFromString(name) else {
                throw DeviceIOError.unavailable("simulator-accessibility", "Required private class \(name) is unavailable")
            }
            return type
        }
        let translation: AnyClass = try requireClass("AXPTranslationObject")
        guard let translationClass = translation as? NSObject.Type else {
            throw DeviceIOError.unavailable("simulator-accessibility", "AXPTranslationObject is not an NSObject")
        }
        self.translationClass = translationClass
        requestClass = try requireClass("AXPTranslatorRequest")
        let response: AnyClass = try requireClass("AXPTranslatorResponse")
        makeRequest = try await runtime.resolve(
            .objc(.method("requestWithTranslation:", as: ((AnyObject?) -> AnyObject?).self)),
            on: requestClass, classMethod: true)
        setRequestType = try await runtime.resolve(
            .objc(.method("setRequestType:", as: ((UInt64) -> Void).self)), on: requestClass)
        setAttributeType = try await runtime.resolve(
            .objc(.method("setAttributeType:", as: ((UInt64) -> Void).self)), on: requestClass)
        setActionType = try await runtime.resolve(
            .objc(.method("setActionType:", as: ((UInt64) -> Void).self)), on: requestClass)
        setClientType = try await runtime.resolve(
            .objc(.method("setClientType:", as: ((UInt64) -> Void).self)), on: requestClass)
        setParameters = try await runtime.resolve(
            .objc(.method("setParameters:", as: ((NSDictionary) -> Void).self)), on: requestClass)
        resultData = try await runtime.resolve(.objc(.method("resultData", as: (() -> AnyObject?).self)), on: response)
        responseError = try await runtime.resolve(.objc(.method("error", as: (() -> UInt64).self)), on: response)
        processIdentifier = try await runtime.resolve(.objc(.method("pid", as: (() -> Int32).self)), on: translation)
        objectID = try await runtime.resolve(.objc(.method("objectID", as: (() -> UInt64).self)), on: translation)
        send = try await runtime.resolve(
            .objc(.method("sendAccessibilityRequestAsync:completionQueue:completionHandler:",
                as: ((AnyObject, DispatchQueue, @escaping Completion) -> Void).self)),
            on: device)
    }

    /// The translator's client type for which a guest also lists the elements that an alert or a sheet covers.
    /// Measured on iOS 27.2: the types 2 to 4 are answered so, and 0 and 1 with what is on the screen.
    private static let automationClient: UInt64 = 2

    /// A reader for one read, whose requests go to `device` and wait for their answers on the calling worker. The read
    /// has ``DeviceOperationLimit/accessibilityRead`` from now for all of its requests.
    ///
    /// - Parameter listsCovered: Whether the guest also answers with the elements that an alert or a sheet covers.
    func reader(for device: AnyObject, listsCovered: Bool = false) -> SimulatorAccessibilityReader {
        let limit = DeviceOperationLimit.accessibilityRead
        let (seconds, attoseconds) = limit.components
        let deadline = DispatchTime.now() + Double(seconds) + Double(attoseconds) / 1e18
        let unanswered = DeviceOperationFailure.noAnswer(operation: "read the device's accessibility", limit: limit)
        return SimulatorAccessibilityReader(
            send: { sent in
                guard DispatchTime.now() < deadline else { throw unanswered }
                // A request about no element still carries a translation object, an empty one.
                let translation = sent.element ?? translationClass.init()
                guard let message = try unsafe makeRequest.unsafeInvoke(on: requestClass, translation) else {
                    throw DeviceIOError.unavailable("simulator-accessibility", "The translator made no request")
                }
                try unsafe setRequestType.unsafeInvoke(on: message, sent.request.rawValue)
                try unsafe setAttributeType.unsafeInvoke(on: message, sent.attribute)
                try unsafe setActionType.unsafeInvoke(on: message, sent.action)
                if listsCovered { try unsafe setClientType.unsafeInvoke(on: message, Self.automationClient) }
                try unsafe setParameters.unsafeInvoke(on: message, sent.parameters as NSDictionary)
                let answered = DispatchSemaphore(value: 0)
                // Written before the signal and read only after it.
                nonisolated(unsafe) var answer: AnyObject?
                let completion: Completion = { response in
                    answer = response
                    answered.signal()
                }
                try unsafe send.unsafeInvoke(on: device, message, Self.answers, completion)
                guard answered.wait(timeout: deadline) == .success else { throw unanswered }
                // CoreSimulator completes without a response when it cannot reach the guest's accessibility service.
                guard let answer else {
                    throw DeviceIOError.unavailable(
                        "simulator-accessibility", "The device's accessibility service did not answer.")
                }
                return .init(
                    error: try unsafe responseError.unsafeInvoke(on: answer),
                    result: try unsafe resultData.unsafeInvoke(on: answer))
            },
            identity: { object in
                guard object.isKind(of: translationClass) else { return nil }
                return SimulatorAccessibilityReader.Identity(
                    processIdentifier: try unsafe processIdentifier.unsafeInvoke(on: object),
                    objectID: try unsafe objectID.unsafeInvoke(on: object))
            })
    }
}

/// One device's `GuestMessages`, which only its workers send.
private struct GuestBridge: @unchecked Sendable {
    private static let notifications = DispatchQueue(label: "dev.lynnswap.NeoSimulator.device-notifications")

    let client: NativeDeviceClient
    /// The SimDevice that the client opened, which the device's owner holds.
    let object: AnyObject
    let messages: GuestMessages

    /// The SimDevice, or a failure once its client has ended.
    var device: AnyObject {
        get throws {
            try client.checkConnected()
            return object
        }
    }

    /// How far the guest has started, from what CoreSimulatorService last reported: this asks the guest nothing.
    func startup() throws -> GuestStartup {
        let device = try device
        let state = try unsafe messages.state.unsafeInvoke(on: device)
        guard state == 2 || state == 3, let status = try unsafe messages.bootStatus.unsafeInvoke(on: device) else {
            return GuestStartup(state: state, status: nil)
        }
        return GuestStartup(state: state, status: GuestStartup.BootStatus(
            value: try unsafe messages.bootStatusValue.unsafeInvoke(on: status),
            isTerminal: try unsafe messages.bootStatusIsTerminal.unsafeInvoke(on: status),
            description: String(describing: status)))
    }

    /// Calls `changed` after each of the device's notifications, which include each change of its state and its boot
    /// status.
    func observe(_ changed: @escaping @Sendable () -> Void) throws -> UInt64 {
        let handler: GuestMessages.NotificationHandler = { _ in changed() }
        return try unsafe messages.registerHandler.unsafeInvoke(on: device, Self.notifications, handler)
    }

    /// Nothing waits for a registration to leave, so its failure can only be logged. The registration belongs to the
    /// SimDevice, so this also reaches it after the connection has ended.
    func stopObservingReportingFailure(_ token: UInt64) {
        do { try unsafe messages.unregisterHandler.unsafeInvoke(on: object, token) }
        catch { hostLog("Could not unregister device notifications: \(error.localizedDescription)") }
    }

    func notificationState(_ name: String) throws -> UInt64 {
        var state: UInt64 = 0
        try withUnsafeMutablePointer(to: &state) {
            try unsafe messages.darwinNotificationState.unsafeInvoke(on: device, $0, name)
        }
        return state
    }

    /// Sets a guest notification's state and posts it. A failure after the state changed says so.
    func send(_ state: UInt64, to name: String) throws {
        try unsafe messages.setDarwinNotificationState.unsafeInvoke(on: device, state, name)
        do { try post(name) } catch { throw GuestNotificationNotPosted(underlying: error) }
    }

    func post(_ name: String) throws {
        try unsafe messages.postDarwinNotification.unsafeInvoke(on: device, name)
    }

    func debugOption(_ option: UInt32) throws -> Bool {
        try unsafe messages.caDebugOption.unsafeInvoke(on: device, option)
    }

    var lastBootDate: Date? { (try? unsafe messages.lastBootedAt.unsafeInvoke(on: device)).flatMap { $0 as Date? } }
}

/// How far a guest has started, as CoreSimulatorService last reported it.
enum GuestStartup: Equatable, Sendable {
    /// A boot's `SimDeviceBootInfo`.
    struct BootStatus: Equatable, Sendable {
        /// 0 booting, 1 waiting on backboardd, 2 waiting on data migration, 3 data migration failed, 4 waiting on the
        /// system app, and `UInt32.max` finished.
        var value: UInt32
        var isTerminal: Bool
        var description: String
    }

    case started
    /// The device is booted, and its boot status says that its data migration failed. The guest starts all the same.
    case startedAfterFailedMigration
    /// What the boot waits for, as a phrase that completes "The device is still starting: …".
    case starting(String)
    /// The device is neither booting nor booted.
    case stopped
    /// How a boot ended before it finished, as a phrase that completes "The device did not finish starting: …".
    case failed(String)

    /// Reads `state`, the device's SimDeviceState, with `status`, the boot status that CoreSimulatorService last
    /// reported for it.
    init(state: UInt, status: BootStatus?) {
        // 2 booting, 3 booted.
        guard state == 2 || state == 3 else {
            self = .stopped
            return
        }
        // CoreSimulatorService reports a status from the start of each boot that it watches. Without one, nothing
        // would report an end to wait for.
        guard let status else {
            self = state == 3 ? .started : .starting("booting")
            return
        }
        if status.value == UInt32.max {
            self = .started
            return
        }
        // CoreSimulator's own monitor stops at a terminal status, so nothing would report a later one.
        guard !status.isTerminal else {
            // WORKAROUND: FB25582236, FB25582241, #606. DataMigrator saves a migration as failed when its progress
            // window does not support the device's screen class: iPhone Air's 39 is not in its table, and iPhone Duo
            // has no main-screen-class in MobileGestalt. Each later boot reports that again without migrating. The
            // guest starts either way, so only Booted is left to report it, as for a boot without a status. Remove
            // this once a runtime migrates those devices without reporting the failure.
            if status.value == 3 {
                self = state == 3 ? .startedAfterFailedMigration : .starting("booting")
            } else {
                self = .failed(status.description)
            }
            return
        }
        let phase = switch status.value {
        case 1: "waiting for backboardd"
        case 2: "migrating its data"
        case 4: "waiting for its system app"
        default: "booting"
        }
        self = .starting(phase)
    }
}

/// A boot that CoreSimulatorService reports as ended before the guest finished starting.
package struct UnfinishedDeviceStartup: LocalizedError, Equatable {
    /// How the boot ended, as a phrase that completes "The device did not finish starting: …".
    package let reason: String

    package var errorDescription: String? { "The device did not finish starting: \(reason)." }
}

/// A guest notification whose state changed, but which did not reach the guest.
package struct GuestNotificationNotPosted: LocalizedError {
    package let underlying: any Error
    package init(underlying: any Error) { self.underlying = underlying }
    package var errorDescription: String? {
        "The device's state changed, but it was not notified: \(underlying.localizedDescription)"
    }
}

/// What a request for a Core Animation debug option found: CoreSimulator drops the change's error, so only reading the
/// option back shows whether it applied.
package struct CADebugOptionChange: Equatable, Sendable {
    package let requested: Bool
    package let observed: Bool
    package init(requested: Bool, observed: Bool) {
        self.requested = requested
        self.observed = observed
    }
}

/// The guest values that the host's commands show, read together.
package struct GuestStateReading: Equatable, Sendable {
    package var notifications: [String: UInt64] = [:]
    /// By `setCADebugOption:`'s option value.
    package var debugOptions: [UInt32: Bool] = [:]
    package init(notifications: [String: UInt64] = [:], debugOptions: [UInt32: Bool] = [:]) {
        self.notifications = notifications
        self.debugOptions = debugOptions
    }
}

/// A device snapshot captured on its worker. These values provide no guest access;
/// use ``SimulatorDeviceSet/client(withIdentifier:)`` for a ``SimulatorDevice``.
/// Inventory includes unavailable devices, unlike the display clients' available-device list.
package struct SimulatorInventorySnapshot: Sendable {
    package struct Device: Sendable {
        package let identifier: String
        package let name: String
        package let runtimeIdentifier: String
        package let runtimeName: String
        package let productFamily: String
        package let state: String
        package let modelIdentifier: String?
        package let deviceTypeIdentifier: String?
        package let isAvailable: Bool
        package let lastUsedAt: Date?
        package let dataPath: String?
    }
    package struct Pair: Sendable {
        package let identifier: String
        package let watch: String
        package let phone: String
        package let isActive: Bool
    }
    package let devices: [Device]
    package let pairs: [Pair]
}

package struct SimulatorDeviceRecord: Sendable {
    package let identifier: String
    package let name: String
    package let descriptiveName: String
    package let runtimeIdentifier: String
    package let runtimeName: String
    package let runtimeVersion: UInt32
    package let productFamily: Int
    package let deviceTypeName: String
    package let deviceTypeIdentifier: String
    package let chromeIdentifier: String?
    package let framebufferMaskURL: URL?
    package var hasFramebufferMask: Bool { framebufferMaskURL != nil }
    package let screenCornerRadius: Double
    package let supportsEnhancedMultitasking: Bool
    package let screenPointsPerInch: Double?
    package let hasUserInterfacePlugin: Bool
    package let deviceSetPath: String?
    package let lastBootDate: Date?
    /// SimDeviceState when it was read: 1 shut down, 2 booting, 3 booted, 4 shutting down.
    package var state: UInt

    fileprivate init?(_ object: AnyObject, deviceSetPath: String?, interface: CoreSimulatorInterface) throws {
        guard let identifier = try unsafe interface.identifier.unsafeInvoke(on: object) else { return nil }
        self.deviceSetPath = deviceSetPath
        self.identifier = identifier.uuidString
        name = try unsafe interface.name.unsafeInvoke(on: object) ?? "iOS Simulator"
        descriptiveName = try unsafe interface.descriptiveName.unsafeInvoke(on: object) ?? name
        runtimeIdentifier = try unsafe interface.deviceRuntimeIdentifier.unsafeInvoke(on: object) ?? ""
        let runtime = try unsafe interface.deviceRuntime.unsafeInvoke(on: object)
        runtimeName = try runtime.flatMap { try unsafe interface.runtimeName.unsafeInvoke(on: $0) } ?? "iOS"
        runtimeVersion = try runtime.map { try unsafe interface.runtimeVersion.unsafeInvoke(on: $0) } ?? 0
        let deviceType = try unsafe interface.deviceType.unsafeInvoke(on: object)
        productFamily = Int(try deviceType.map { try unsafe interface.productFamily.unsafeInvoke(on: $0) } ?? 0)
        deviceTypeName = try deviceType.flatMap { try unsafe interface.deviceTypeName.unsafeInvoke(on: $0) } ?? ""
        deviceTypeIdentifier = try deviceType.flatMap { try unsafe interface.deviceTypeIdentifier.unsafeInvoke(on: $0) } ?? ""
        chromeIdentifier = try deviceType.flatMap { try unsafe interface.chromeIdentifier.unsafeInvoke(on: $0) }
        framebufferMaskURL = try deviceType.flatMap { try unsafe interface.framebufferMaskURL.unsafeInvoke(on: $0) }.map { $0 as URL }
        let capabilities = try deviceType.flatMap { try unsafe interface.deviceTypeCapabilities.unsafeInvoke(on: $0) }
        let deviceCapabilities = capabilities?["capabilities"] as? NSDictionary
        screenCornerRadius = (deviceCapabilities?["DeviceCornerRadius"] as? NSNumber)?.doubleValue ?? 0
        supportsEnhancedMultitasking = deviceCapabilities?["DeviceSupportsEnhancedMultitasking"] as? Bool ?? false
        screenPointsPerInch = try deviceType.map {
            Double(try unsafe interface.mainScreenDPI.unsafeInvoke(on: $0).width)
                / Double(try unsafe interface.mainScreenScale.unsafeInvoke(on: $0))
        }
        hasUserInterfacePlugin =
            try deviceType.flatMap { try unsafe interface.userInterfaceIdentifier.unsafeInvoke(on: $0) } != nil
        lastBootDate = try unsafe interface.guest.lastBootedAt.unsafeInvoke(on: object).map { $0 as Date }
        state = try unsafe interface.guest.state.unsafeInvoke(on: object)
    }

    /// A booted iPhone that no SimDevice stands behind: see ``SimulatorDeviceSet/shared(interface:developerDirectory:path:listing:)``.
    init(listed identifier: String, deviceSetPath: String?) {
        self.identifier = identifier
        self.deviceSetPath = deviceSetPath
        name = identifier
        descriptiveName = identifier
        runtimeIdentifier = ""
        runtimeName = ""
        runtimeVersion = 0
        // CoreSimulator's product family of an iPhone.
        productFamily = 1
        deviceTypeName = ""
        deviceTypeIdentifier = ""
        chromeIdentifier = nil
        framebufferMaskURL = nil
        screenCornerRadius = 0
        supportsEnhancedMultitasking = false
        screenPointsPerInch = nil
        hasUserInterfacePlugin = false
        lastBootDate = nil
        state = 3
    }
}

/// A device's shared CoreSimulator connection and cached state.
///
/// The set creates it lazily and updates its values after each read. Persistent clients survive
/// window closure and reboot; temporary clients last for their leases. Deletion or connection invalidation ends it: old requests
/// fail unsent, and the next lookup opens a new client.
/// It retains its context and set while held, because SimDevice references its set weakly.
@MainActor
package final class SimulatorDevice {
    package private(set) var record: SimulatorDeviceRecord
    /// The underlying SimDevice of the device's own context, for a display that binds to it.
    package var handle: SimDeviceHandle { SimDeviceHandle(unchecked: object) }
    let object: AnyObject
    /// The already-open context supplied to SimulatorKit's chrome view.
    package let serviceContext: AnyObject
    package var identifier: String { record.identifier }
    package var name: String { record.name }
    /// Runtime, build, and type description shown while Option is held.
    package var descriptiveName: String { record.descriptiveName }
    package var runtimeIdentifier: String { record.runtimeIdentifier }
    package var runtimeName: String { record.runtimeName }
    /// `SimDeviceType.productFamilyID`: 1 iPhone, 2 iPad, 3 TV, 4 Watch, 7 Vision.
    package var productFamily: Int { record.productFamily }
    package var deviceTypeName: String { record.deviceTypeName }
    package var deviceTypeIdentifier: String { record.deviceTypeIdentifier }
    package var chromeIdentifier: String? { record.chromeIdentifier }
    package var hasFramebufferMask: Bool { record.hasFramebufferMask }
    /// DeviceCornerRadius in points; zero for a square screen.
    package var screenCornerRadius: Double { record.screenCornerRadius }
    /// DeviceSupportsEnhancedMultitasking capability (Stage Manager).
    package var supportsEnhancedMultitasking: Bool { record.supportsEnhancedMultitasking }
    /// mainScreenDPI.width / mainScreenScale, or nil without a device type.
    package var screenPointsPerInch: Double? { record.screenPointsPerInch }
    /// `SimRuntime.version`, packed as major << 16 | minor << 8 | patch.
    package var runtimeVersion: UInt32 { record.runtimeVersion }
    /// Whether SimulatorKit should load the device type's user-interface profile.
    package var hasUserInterfacePlugin: Bool { record.hasUserInterfacePlugin }
    /// Nil denotes the default device set.
    package var deviceSetPath: String? { record.deviceSetPath }
    /// The owner of this device's requests that CoreSimulator answers on the host, which every object made for the
    /// device shares. Requests that the guest answers wait on `bridge` instead, so one held there does not hold these.
    package let channel: SimulatorDeviceChannel
    /// The owner of SimulatorKit's registrations for this device's screens. They wait for a screen's queue rather than
    /// for CoreSimulator, so a request that `channel` is still waiting for does not hold them back.
    package let screenChannel: SimulatorDeviceChannel
    private let bridge: SimulatorDeviceChannel
    private let interface: CoreSimulatorInterface
    private let client: NativeDeviceClient
    private let logPath: String?
    private let memoryWarningFilePath: String?
    private let dataPath: String?
    /// Requests waiting for the guest to start, which the end of the connection wakes.
    private var startupWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// The boot whose failed data migration has been logged, `Date.distantPast` for a boot without a date.
    private var failedMigrationLoggedBoot: Date?
    private var guest: GuestBridge { GuestBridge(client: client, object: object, messages: interface.guest) }

    fileprivate init(_ opened: NativeDeviceClient.OpenedDevice, client: NativeDeviceClient,
                     interface: CoreSimulatorInterface, screenChannel: SimulatorDeviceChannel) {
        record = opened.record
        object = opened.object
        serviceContext = opened.context
        logPath = opened.logPath
        memoryWarningFilePath = opened.memoryWarningFilePath
        dataPath = opened.dataPath
        self.client = client
        self.interface = interface
        channel = client.channel
        self.screenChannel = screenChannel
        bridge = client.bridge
    }

    /// Its set holds it until it ends, so this comes only after that.
    deinit { client.release() }

    fileprivate func update(_ record: SimulatorDeviceRecord) { self.record = record }
    fileprivate func removeFromSet() { record.state = 0 }

    /// A request waiting for the guest finds the end when it reads the device again.
    fileprivate func connectionEnded() {
        for waiter in startupWaiters.values { waiter.yield() }
    }

    /// Returns once CoreSimulatorService reports that the guest has finished starting, which is when its own services
    /// answer. `progress` hears what the boot waits for, each time that changes while this waits. A device whose boot
    /// has no status, as one booted before CoreSimulatorService watched it, or whose status says that its data
    /// migration failed, counts as started once it is booted. Throws if the device stops, or
    /// ``UnfinishedDeviceStartup`` if its boot ends unfinished, and cancellation ends the wait.
    package func waitForStartup(progress: @escaping @MainActor (String) -> Void) async throws {
        try await waitForStartup(on: channel, progress: progress)
    }

    /// Reads and observes the startup on `channel`, the one that the requests waiting for it take, so that the wait
    /// adds no other worker's calls to theirs.
    private func waitForStartup(on channel: SimulatorDeviceChannel,
                                progress: @escaping @MainActor (String) -> Void = { _ in }) async throws {
        let waiter = UUID()
        var changes: AsyncStream<Void>.Iterator?
        var token: UInt64?
        var reported: String?
        defer {
            startupWaiters.removeValue(forKey: waiter)?.finish()
            if let token {
                channel.cleanUp("stop observing the device's startup") { [guest] in guest.stopObservingReportingFailure(token) }
            }
        }
        while true {
            switch try await channel.read("read how far the device has started", { [guest] in try guest.startup() }) {
            case .started: return
            case .startedAfterFailedMigration:
                logFailedMigration()
                return
            case .stopped:
                throw DeviceIOError.unavailable("simulator-operation", "The device is not running.")
            case .failed(let reason):
                throw UnfinishedDeviceStartup(reason: reason)
            case .starting(let phase):
                if phase != reported {
                    reported = phase
                    progress(phase)
                }
                if changes == nil {
                    // The next read follows the observation, since the guest can finish starting before it begins.
                    let (stream, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
                    startupWaiters[waiter] = changed
                    changes = stream.makeAsyncIterator()
                    token = try await channel.read("observe the device's startup", lateCompletion: { [guest] result in
                        if case .success(let token) = result { guest.stopObservingReportingFailure(token) }
                    }) { [guest] in try guest.observe { changed.yield() } }
                } else if await changes?.next(isolation: #isolation) == nil {
                    throw CancellationError()
                }
            }
        }
    }

    /// Says once for each boot that its startup counts from Booted, since every request that waits for the startup
    /// reads it again.
    private func logFailedMigration() {
        let boot = record.lastBootDate ?? .distantPast
        guard failedMigrationLoggedBoot != boot else { return }
        failedMigrationLoggedBoot = boot
        hostLog("CoreSimulatorService reports that the data migration of \(name) failed. "
            + "Its guest starts all the same, so its startup counts from Booted.")
    }

    /// The bridge's channel, once the guest has started. CoreSimulatorBridge answers one request at a time, and one sent
    /// earlier can wait on a guest service that has yet to start, as a Core Animation debug option waits on the render
    /// server, and hold every request after it, CoreSimulator's own boot monitor's among them.
    private func startedBridge() async throws -> SimulatorDeviceChannel {
        try await waitForStartup(on: bridge)
        return bridge
    }

    /// SimDeviceState as the set last reported it; 3 means booted and 0 that the set no longer lists the device.
    package var state: UInt { record.state }

    /// Identifies a boot, as the set last reported it; nil if the device has none.
    package var lastBootDate: Date? { record.lastBootDate }

    /// The SimDeviceState that the device reports now, for when what it was last reported to be is not enough.
    package func currentState() async throws -> UInt {
        try await channel.read("read the device's state") { [guest] in
            try unsafe guest.messages.state.unsafeInvoke(on: guest.device)
        }
    }

    /// Which of `features` the device supports. `SimDevice supportsFeature:` reads its device type and runtime, which
    /// wait on CoreSimulator's queues.
    package func supportedFeatures(_ features: [String]) async throws -> Set<String> {
        try await channel.read("read the device's features") { [guest] in
            Set(try features.filter { try unsafe guest.messages.supportsFeature.unsafeInvoke(on: guest.device, $0) })
        }
    }

    /// Reads and flips the appearance as one step, so that no other request runs between them.
    package func toggleAppearance() async throws {
        try await startedBridge().change("toggle the device's appearance") { [guest] in
            let style = try unsafe guest.messages.interfaceStyle.unsafeInvoke(on: guest.device)
            try unsafe guest.messages.setInterfaceStyle.unsafeInvoke(on: guest.device, style == 2 ? 1 : 2)
        }
    }

    package func postNotification(_ name: String) async throws {
        try await startedBridge().change("post \(name) in the device") { [guest] in try guest.post(name) }
    }

    /// The guest's state of a Darwin notification.
    package func notificationState(_ name: String) async throws -> UInt64 {
        try await startedBridge().read("read \(name) from the device") { [guest] in try guest.notificationState(name) }
    }

    /// Sets a guest notification's state and posts it as one step. Throws ``GuestNotificationNotPosted`` when the state
    /// changed and only the post failed.
    package func sendNotificationState(_ name: String, to state: UInt64) async throws {
        try await startedBridge().change("change \(name) in the device") { [guest] in try guest.send(state, to: name) }
    }

    /// Reads a guest notification's state, then sets and posts what `change` makes of it, as one step. Returns the state
    /// it set. Throws ``GuestNotificationNotPosted`` when the state changed and only the post failed.
    package func updateNotificationState(_ name: String, _ change: @escaping @Sendable (UInt64) -> UInt64) async throws {
        try await startedBridge().change("change \(name) in the device") { [guest] in
            try guest.send(change(try guest.notificationState(name)), to: name)
        }
    }

    /// CoreSimulator content-size values: 1–12, from Extra Small to Accessibility XXXL.
    package func contentSizeCategory() async throws -> Int {
        try await startedBridge().read("read the device's text size") { [guest] in
            try unsafe guest.messages.contentSizeCategory.unsafeInvoke(on: guest.device)
        }
    }

    package func setContentSizeCategory(_ category: Int) async throws {
        try await startedBridge().change("change the device's text size") { [guest] in
            try unsafe guest.messages.setContentSizeCategory.unsafeInvoke(on: guest.device, category)
        }
    }

    /// Reads the text size and sets what `change` makes of it, if anything, as one step.
    package func updateContentSizeCategory(_ change: @escaping @Sendable (Int) throws -> Int?) async throws {
        try await startedBridge().change("change the device's text size") { [guest] in
            let category = try unsafe guest.messages.contentSizeCategory.unsafeInvoke(on: guest.device)
            if let updated = try change(category) {
                try unsafe guest.messages.setContentSizeCategory.unsafeInvoke(on: guest.device, updated)
            }
        }
    }

    /// Atomically reads Increase Contrast (0 unknown, 1 off, 2 on) and applies `change`.
    package func updateIncreaseContrast(_ change: @escaping @Sendable (Int) throws -> Bool) async throws {
        try await startedBridge().change("change the device's Increase Contrast") { [guest] in
            let enabled = try change(try unsafe guest.messages.increaseContrastMode.unsafeInvoke(on: guest.device))
            try unsafe guest.messages.setIncreaseContrast.unsafeInvoke(on: guest.device, enabled)
        }
    }

    /// Waits for CoreSimulator's completion for at most ``DeviceOperationLimit/cloudSync``, and ends with its caller,
    /// since the sync goes on without being waited for.
    package func triggerCloudSync() async throws {
        let operation = "trigger an iCloud sync"
        let (answer, continuation) = AsyncThrowingStream.makeStream(of: Never.self)
        nonisolated(unsafe) let completion: CoreSimulatorInterface.CloudSyncCompletion = { error in
            continuation.finish(throwing: error)
        }
        try await startedBridge().change(operation) { [guest] in
            try unsafe guest.messages.triggerCloudSync.unsafeInvoke(on: guest.device, .main, completion)
        }
        let limit = DeviceOperationLimit.cloudSync
        let deadline = Task {
            try await Task.sleep(for: limit)
            continuation.finish(throwing: DeviceOperationFailure.outcomeUnknown(operation: operation, cause: .timedOut(limit)))
        }
        defer { deadline.cancel() }
        for try await _ in answer {}
        if Task.isCancelled { throw DeviceOperationFailure.outcomeUnknown(operation: operation, cause: .cancelled) }
    }

    package func logDirectory() throws -> URL {
        guard let path = logPath else {
            throw DeviceIOError.io("simulator-operation", "The device did not report its log folder.")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Guest file used by SimDevice.simulateMemoryWarning.
    package func memoryWarningFile() throws -> URL {
        guard let path = memoryWarningFilePath else {
            throw DeviceIOError.io("simulator-operation", "The device did not report where to signal a memory warning.")
        }
        return URL(fileURLWithPath: path)
    }

    /// The guest reads extended_display.plist whenever TVOut modes change.
    /// Its stark flag marks the screen as a CarPlay display.
    package func extendedDisplayFile() throws -> URL {
        guard let path = dataPath else {
            throw DeviceIOError.io("simulator-operation", "The device did not report its data folder.")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Simulator/extended_display.plist")
    }

    /// Sends a counted CarPlay request; each start needs one end. Throws CarPlayRequestMoot if the device is no longer in
    /// `boot` when the request runs.
    package func setCarPlayEnabled(_ enabled: Bool, inBoot boot: Date?) async throws {
        try await startedBridge().change(enabled ? "start CarPlay on the device" : "stop CarPlay on the device") { [guest] in
            // A restart between this check and guest delivery cannot be detected here.
            guard guest.lastBootDate == boot else { throw CarPlayRequestMoot() }
            try unsafe guest.messages.enableCarPlay.unsafeInvoke(on: guest.device, enabled)
        }
    }

    /// The guest values that `notifications` and `debugOptions` name, read as one step. CoreSimulator drops the error of a
    /// debug option's read, so false can also mean that it failed.
    package func guestState(notifications: [String], debugOptions: [UInt32]) async throws -> GuestStateReading {
        try await startedBridge().read("read the device's state") { [guest] in
            var reading = GuestStateReading()
            for name in notifications { reading.notifications[name] = try guest.notificationState(name) }
            for option in debugOptions { reading.debugOptions[option] = try guest.debugOption(option) }
            return reading
        }
    }

    /// Reads a Core Animation debug option, sets the opposite and reads it back, as one step.
    package func toggleCADebugOption(_ option: UInt32, title: String) async throws -> CADebugOptionChange {
        try await startedBridge().change("change \(title) on the device") { [guest] in
            let enabled = try !guest.debugOption(option)
            try unsafe guest.messages.setCADebugOption.unsafeInvoke(on: guest.device, option, enabled)
            return CADebugOptionChange(requested: enabled, observed: try guest.debugOption(option))
        }
    }

    /// The frontmost application of the main display with its elements as VoiceOver reads them, which are the elements
    /// accessible on the screen now. Nil if the guest names no application: the first request after a boot starts the
    /// guest's accessibility, which names none for some seconds, so a caller that needs the application asks again.
    package func frontmostAccessibilityElements() async throws -> SimulatorAccessibilityElement? {
        try await startedBridge().read("read the device's accessibility") { [guest] in
            try guest.messages.accessibility.get().reader(for: guest.device).frontmostApplication()
        }
    }

    /// The element at `point` of the main display, in points from its top-left corner, in whichever process draws there.
    /// It comes without its children. Nil if nothing accessible is there. Web content can answer with an element whose
    /// frame does not contain the point, so a caller that needs the element under the point compares the frame.
    package func accessibilityElement(at point: CGPoint) async throws -> SimulatorAccessibilityElement? {
        try await startedBridge().read("read the device's accessibility") { [guest] in
            try guest.messages.accessibility.get().reader(for: guest.device).element(at: point)
        }
    }

    /// The application of a guest process with its elements, among them those that an alert or a sheet covers. It has
    /// no elements while the application is not on the screen. Nil if the guest names no application for the process.
    package func accessibilityElements(ofProcess processIdentifier: Int32) async throws -> SimulatorAccessibilityElement? {
        try await startedBridge().read("read the device's accessibility") { [guest] in
            try guest.messages.accessibility.get().reader(for: guest.device, listsCovered: true)
                .application(processIdentifier: processIdentifier)
        }
    }

    /// Performs `action` on one element of a guest process's application, whether or not an alert or a sheet covers
    /// it: the one whose index `choose` answers with, among the application's elements as they are when the action is
    /// asked for, in the order that they are read in and each without its children. Throws a
    /// ``SimulatorAccessibilityActionFailure`` when `choose` answers with none, and for a press that the element
    /// refuses.
    package func performAccessibilityAction(
        _ action: SimulatorAccessibilityAction, inProcess processIdentifier: Int32,
        on choose: @escaping @Sendable ([SimulatorAccessibilityElement]) -> Int?
    ) async throws {
        try await startedBridge().change("change an element on the device") { [guest] in
            try guest.messages.accessibility.get().reader(for: guest.device, listsCovered: true)
                .perform(action, inProcess: processIdentifier, on: choose)
        }
    }

    /// A connection to the device's Web Inspector service, whose socket the guest's environment names. It connects when
    /// it is first asked for pages, and stays connected for as long as it is kept.
    package func webInspector() async throws -> SimulatorWebInspector {
        let path = try await startedBridge().read("find the device's Web Inspector") { [guest] in
            try unsafe guest.messages.environmentValue.unsafeInvoke(on: guest.device, "RWI_LISTEN_SOCKET", nil)
        }
        guard let path, !path.isEmpty else {
            throw DeviceIOError.unavailable("simulator-web-inspector", "The device has no Web Inspector service.")
        }
        return SimulatorWebInspector(socketPath: path)
    }

    /// Recorded routes in runtime order; empty if none are reported.
    package func locationScenarios() async throws -> [LocationScenario] {
        try await startedBridge().read("read the device's location scenarios") { [guest] in
            try unsafe guest.messages.availableLocationScenarios.unsafeInvoke(on: guest.device)?.compactMap { scenario in
                guard let name = scenario["name"] as? String else { return nil }
                return LocationScenario(name: name, localizedName: scenario["localizedName"] as? String ?? name)
            } ?? []
        }
    }

    package func clearSimulatedLocation() async throws {
        try await startedBridge().change("clear the device's simulated location") { [guest] in
            try unsafe guest.messages.clearSimulatedLocation.unsafeInvoke(on: guest.device)
        }
    }

    package func setLocation(latitude: Double, longitude: Double) async throws {
        try await startedBridge().change("set the device's simulated location") { [guest] in
            try unsafe guest.messages.setLocation.unsafeInvoke(on: guest.device, latitude, longitude)
        }
    }

    package func setLocationScenario(_ name: String) async throws {
        try await startedBridge().change("run a location scenario on the device") { [guest] in
            try unsafe guest.messages.setLocationScenario.unsafeInvoke(on: guest.device, name)
        }
    }

    /// Uses the byte-sized keyboard type returned by IndigoHIDGetKeyboardType.
    package func setHardwareKeyboardEnabled(_ enabled: Bool, keyboardType: UInt8) async throws {
        try await startedBridge().change("change the device's hardware keyboard") { [guest] in
            try unsafe guest.messages.setHardwareKeyboard.unsafeInvoke(on: guest.device, enabled, keyboardType)
        }
    }

    package func setKeyboardLanguage(_ language: String) async throws {
        try await startedBridge().change("change the device's keyboard language") { [guest] in
            try unsafe guest.messages.setKeyboardLanguage.unsafeInvoke(on: guest.device, language)
        }
    }

    /// Returns a caller-owned send right. Fails unless the guest is booted. A lookup that returns after its caller stopped
    /// waiting releases the right it got.
    package func lookUp(_ name: String) async throws -> UInt32 {
        try await channel.read("look up the device's \(name) service", lateCompletion: { result in
            if case .success(let port) = result { mach_port_deallocate(mach_task_self_, port) }
        }) { [guest] in
            try autoreleasepool {
                // The method stores an autoreleased error, so the slot must not own it.
                let slot = UnsafeMutablePointer<Int>.allocate(capacity: 1)
                defer { slot.deallocate() }
                unsafe slot.initialize(to: 0)
                let error = unsafe AutoreleasingUnsafeMutablePointer<NSError?>(slot)
                let port = try unsafe guest.messages.lookup.unsafeInvoke(on: guest.device, name, error)
                // MACH_PORT_NULL and MACH_PORT_DEAD are not rights.
                guard port != 0, port != UInt32.max else {
                    throw unsafe error.pointee ?? DeviceIOError.io("simulator-operation", "The device did not provide \(name).")
                }
                return port
            }
        }
    }
}

/// Recorded location route supplied by the runtime.
package struct LocationScenario: Equatable, Sendable {
    /// CoreSimulator identifier.
    package let name: String
    /// Display title.
    package let localizedName: String

    package init(name: String, localizedName: String) {
        self.name = name
        self.localizedName = localizedName
    }
}

/// Owns one developer directory's device set and its cached records.
///
/// Opening, listing, and state reads run on the set's channel worker. Cached values stay
/// readable during blocked calls; ``CoalescedChannelRead`` shares refreshes.
/// The set creates a ``SimulatorDevice`` only when guest access is requested.
@MainActor
package final class SimulatorDeviceSet {
    private static var sets: [DeviceSetAddress: SimulatorDeviceSet] = [:]

    /// Returns the set owner; native opening is deferred to its first worker request.
    /// `listing` overrides reported identifiers for a newly created owner, leaving other native
    /// behavior intact.
    package static func shared(interface: CoreSimulatorInterface, developerDirectory: String,
                               path: String? = nil, listing: [String]? = nil) -> SimulatorDeviceSet {
        let address = DeviceSetAddress(developerDirectory: developerDirectory, path: path)
        if let set = sets[address] { return set }
        let set = SimulatorDeviceSet(interface: interface, address: address, listing: listing)
        sets[address] = set
        return set
    }

    /// The owner of the default set of `xcodeURL`, or of the set at `path`, after loading CoreSimulator.
    package static func load(xcodeURL: URL, path: String? = nil) async throws -> SimulatorDeviceSet {
        shared(interface: try await .load(),
               developerDirectory: xcodeURL.appendingPathComponent("Contents/Developer").path, path: path)
    }

    package let address: DeviceSetAddress
    package let channel: SimulatorDeviceChannel
    /// Available devices as the set last reported them, ordered by runtime, type, and name.
    package private(set) var devices: [SimulatorDeviceRecord] = []
    private let interface: CoreSimulatorInterface
    private let native: NativeDeviceSet
    private let reads: CoalescedChannelRead<[SimulatorDeviceRecord]>
    /// By uppercased UDID. An entry outlives a failed or abandoned opening, so that a call still running on the device's
    /// worker leaves what it opens for the next request.
    private var clients: [String: DeviceClient] = [:]

    private struct DeviceClient {
        let native: NativeDeviceClient
        var device: SimulatorDevice?
        var opening: SharedTask<SimulatorDevice?>?
        var persistent = false
        var temporaryUsers = 0
    }

    private init(interface: CoreSimulatorInterface, address: DeviceSetAddress, listing: [String]?) {
        self.interface = interface
        self.address = address
        let native = NativeDeviceSet(interface: interface, address: address)
        self.native = native
        channel = DeviceIOHub.shared.channel(for: .deviceSet(address))
        reads = CoalescedChannelRead(channel: channel, operation: "read the device set",
                                     limit: DeviceOperationLimit.deviceSet) {
            try listing?.map { SimulatorDeviceRecord(listed: $0, deviceSetPath: address.path) } ?? native.readDevices()
        }
        reads.onRead = { [weak self] in self?.publish($0) }
    }

    /// Reads the set again and returns its devices. `limit` ends only this caller's wait: the read goes on, and what it
    /// finds is published when it returns.
    @discardableResult
    package func refresh(waitingAtMost limit: Duration? = nil) async throws -> [SimulatorDeviceRecord] {
        try await reads.refresh(waitingAtMost: limit)
        return devices
    }

    package func inventory() async throws -> SimulatorInventorySnapshot {
        try await channel.read("read the simulator inventory", limit: DeviceOperationLimit.deviceSet) { [native] in
            try native.readInventory()
        }
    }

    /// The set's path, resolved by CoreSimulator.
    package func resolvedPath() async throws -> String {
        try await channel.read("open the device set", limit: DeviceOperationLimit.deviceSet) { [native] in
            try native.open().path
        }
    }

    /// The creation catalog with every pairing CoreSimulator accepts, which it validates on the same worker.
    package func readCatalog() async throws -> SimulatorCatalog.Snapshot {
        try await channel.read("read the creation catalog", limit: DeviceOperationLimit.deviceSet) { [native] in
            try native.readCatalog()
        }
    }

    /// Opens a device client on its worker, or returns nil if the device is absent.
    /// Concurrent callers share the opening. Failure permits retry on the same worker,
    /// preventing overlapping openings or native requests.
    package func client(withIdentifier identifier: String) async throws -> SimulatorDevice? {
        try await client(withIdentifier: identifier, persistent: true)
    }

    /// Shares an existing client without keeping a connection after the last temporary consumer leaves.
    package func leaseClient(withIdentifier identifier: String) async throws -> SimulatorDeviceLease? {
        let key = identifier.uppercased()
        var cached = clients[key] ?? DeviceClient(native: makeClient(key))
        cached.temporaryUsers += 1
        clients[key] = cached
        let native = cached.native
        do {
            guard let device = try await client(withIdentifier: key, persistent: false) else {
                releaseTemporaryClient(key, native: native)
                return nil
            }
            return SimulatorDeviceLease(device: device) { [weak self] in self?.releaseTemporaryClient(key, native: native) }
        } catch {
            releaseTemporaryClient(key, native: native)
            throw error
        }
    }

    private func releaseTemporaryClient(_ key: String, native: NativeDeviceClient) {
        guard var cached = clients[key], cached.native === native else { return }
        cached.temporaryUsers -= 1
        if cached.temporaryUsers == 0, !cached.persistent {
            clients[key] = nil
            if cached.device == nil { native.release() }
        } else { clients[key] = cached }
    }

    private func client(withIdentifier identifier: String, persistent: Bool) async throws -> SimulatorDevice? {
        let key = identifier.uppercased()
        var client = clients[key] ?? DeviceClient(native: makeClient(key))
        client.persistent = client.persistent || persistent
        if let device = client.device { clients[key] = client; return device }
        let opening = client.opening ?? open(client.native, key)
        client.opening = opening
        clients[key] = client
        return try await opening.value()
    }

    private func makeClient(_ key: String) -> NativeDeviceClient {
        let device = DeviceAddress(identifier: key, deviceSetPath: address.path)
        return NativeDeviceClient(identifier: key, address: address, channel: DeviceIOHub.shared.channel(for: .device(device)),
                                  bridge: DeviceIOHub.shared.channel(for: .bridge(device)), interface: interface) {
            [weak self] client, deviceWasDeleted in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.clientEnded(client, key, deviceWasDeleted: deviceWasDeleted) }
            }
        }
    }

    private func open(_ client: NativeDeviceClient, _ key: String) -> SharedTask<SimulatorDevice?> {
        let operation = "open the device's connection to CoreSimulator"
        return SharedTask(operation) { [self] in
            defer { if clients[key]?.native === client { clients[key]?.opening = nil } }
            let opened = try await client.channel.read(operation, limit: DeviceOperationLimit.deviceSet) { try client.open() }
            guard clients[key]?.native === client else {
                throw DeviceIOError.unavailable("simulator-runtime", "The device's connection to CoreSimulator ended while it opened.")
            }
            guard let opened else {
                clients[key] = nil
                return nil
            }
            let screens = DeviceAddress(identifier: key, deviceSetPath: address.path)
            let device = SimulatorDevice(opened, client: client, interface: interface,
                                         screenChannel: DeviceIOHub.shared.channel(for: .screens(screens)))
            clients[key]?.device = device
            return device
        }
    }

    /// The next request opens another client on the same worker, so it cannot overlap a held call of this one. One that no
    /// device was made from has no holder to release it.
    private func clientEnded(_ client: NativeDeviceClient, _ key: String, deviceWasDeleted: Bool) {
        if !deviceWasDeleted { hostLog("CoreSimulator ended the connection of the device \(key).") }
        guard let current = clients[key], current.native === client else { return client.release() }
        clients[key] = nil
        guard let device = current.device else { return client.release() }
        if deviceWasDeleted { device.removeFromSet() }
        device.connectionEnded()
    }

    /// Registers `handler` for changes to the set's devices, on the main queue.
    package func observe(_ handler: @escaping @MainActor @Sendable () -> Void) async throws -> UInt64 {
        try await channel.read("observe the device set", limit: DeviceOperationLimit.deviceSet, lateCompletion: { [native] result in
            if case .success(let token) = result { native.stopObservingReportingFailure(token) }
        }) { [native] in try native.observe(handler) }
    }

    /// Subscribes before reading so a state transition cannot fall between the check and the wait.
    package func waitForDevice(_ identifier: String, until predicate: (SimulatorDeviceRecord) -> Bool,
                               deadline: ContinuousClock.Instant) async throws -> SimulatorDeviceRecord? {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = try await observe { continuation.yield(()) }
        let timeout = Task {
            do { try await Task.sleep(until: deadline) } catch { return }
            continuation.finish()
        }
        defer { timeout.cancel(); continuation.finish(); _ = stopObserving(token) }
        continuation.yield(())
        for await _ in changes {
            try Task.checkCancellation()
            guard let device = try await refresh().first(where: { $0.identifier == identifier }) else { return nil }
            if predicate(device) { return device }
        }
        try Task.checkCancellation()
        throw DeviceIOError.unavailable("simulator-state-timeout", "The simulator did not finish changing state before the operation deadline.")
    }

    /// Removes a registration once no call holds the worker. The task ends when it has, for whoever has to report it.
    package func stopObserving(_ token: UInt64) -> Task<Void, Never> {
        let (removal, finished) = AsyncStream.makeStream(of: Never.self)
        channel.cleanUp("stop observing the device set") { [native] in
            native.stopObservingReportingFailure(token)
            finished.finish()
        }
        return Task { for await _ in removal {} }
    }

    package nonisolated func healthChanges() -> AsyncStream<DeviceChannelHealth> { channel.healthChanges() }

    /// A device that the available list omits may only have lost its runtime, so that says nothing about its client.
    private func publish(_ records: [SimulatorDeviceRecord]) {
        devices = records
        let listed = Dictionary(records.map { ($0.identifier.uppercased(), $0) }) { first, _ in first }
        for (key, client) in clients {
            if let record = listed[key] { client.device?.update(record) } else { client.device?.removeFromSet() }
        }
    }
}

@MainActor
package final class SimulatorDeviceLease {
    package let device: SimulatorDevice
    private let release: () -> Void

    fileprivate init(device: SimulatorDevice, release: @escaping () -> Void) {
        self.device = device
        self.release = release
    }

    isolated deinit { release() }
}

/// CoreSimulator's context and set. Only the worker of the set's channel touches this.
private final class NativeDeviceSet: @unchecked Sendable {
    struct Opened {
        let context: AnyObject
        let object: AnyObject
        let path: String
        /// Tool argument; nil for the default device set.
        let toolPath: String?
    }

    private let interface: CoreSimulatorInterface
    private let address: DeviceSetAddress
    private var opened: Opened?

    init(interface: CoreSimulatorInterface, address: DeviceSetAddress) {
        self.interface = interface
        self.address = address
    }

    /// Opens the set once. A call that outlives its caller's wait still leaves it open for the next request.
    func open() throws -> Opened {
        if let opened { return opened }
        let context = try unsafe interface.sharedContext.unsafeInvoke(
            on: interface.serviceClass as AnyObject, address.developerDirectory)
        // SimServiceContext returns subscribed sets. Subscribing again replays every device's runtime policy.
        let object: AnyObject
        if let path = address.path {
            object = try unsafe interface.deviceSetWithPath.unsafeInvoke(on: context, path)
        } else {
            object = try unsafe interface.defaultDeviceSet.unsafeInvoke(on: context)
        }
        let path = try unsafe interface.setPath.unsafeInvoke(on: object) ?? address.path ?? ""
        let opened = Opened(context: context, object: object, path: path, toolPath: address.path == nil ? nil : path)
        self.opened = opened
        return opened
    }

    func readDevices() throws -> [SimulatorDeviceRecord] {
        let opened = try open()
        return try unsafe interface.availableDevices.unsafeInvoke(on: opened.object).compactMap {
            try SimulatorDeviceRecord($0, deviceSetPath: opened.toolPath, interface: interface)
        }
    }

    func readInventory() throws -> SimulatorInventorySnapshot {
        let opened = try open(), messages = interface.inventory
        let devices = try unsafe interface.devicesByUDID.unsafeInvoke(on: opened.object).allValues.compactMap { object -> SimulatorInventorySnapshot.Device? in
            let object = object as AnyObject
            guard let identifier = try unsafe interface.identifier.unsafeInvoke(on: object)?.uuidString else { return nil }
            let runtimeID = try unsafe interface.deviceRuntimeIdentifier.unsafeInvoke(on: object) ?? ""
            let runtime = try unsafe interface.deviceRuntime.unsafeInvoke(on: object)
            let type = try unsafe interface.deviceType.unsafeInvoke(on: object)
            return try SimulatorInventorySnapshot.Device(
                identifier: identifier,
                name: unsafe interface.name.unsafeInvoke(on: object) ?? "iOS Simulator",
                runtimeIdentifier: runtimeID,
                runtimeName: runtime.flatMap { try unsafe interface.runtimeName.unsafeInvoke(on: $0) } ?? runtimeID,
                productFamily: type.flatMap { try unsafe messages.productFamily.unsafeInvoke(on: $0) } ?? "",
                state: unsafe messages.state.unsafeInvoke(on: object) ?? "Unknown",
                modelIdentifier: type.flatMap { try unsafe messages.modelIdentifier.unsafeInvoke(on: $0) },
                deviceTypeIdentifier: type.flatMap { try unsafe interface.deviceTypeIdentifier.unsafeInvoke(on: $0) },
                // SimDevice.available already validates its runtime, including the required files.
                isAvailable: unsafe messages.available.unsafeInvoke(on: object),
                lastUsedAt: unsafe messages.lastUsedAt.unsafeInvoke(on: object).map { $0 as Date },
                dataPath: unsafe interface.dataPath.unsafeInvoke(on: object))
        }
        let pairs = try unsafe interface.devicePairsByUUID.unsafeInvoke(on: opened.object).allValues.compactMap { object -> SimulatorInventorySnapshot.Pair? in
            let object = object as AnyObject
            guard let identifier = try unsafe messages.pairIdentifier.unsafeInvoke(on: object)?.uuidString,
                  let watch = try unsafe messages.watch.unsafeInvoke(on: object),
                  let phone = try unsafe messages.phone.unsafeInvoke(on: object),
                  let watchID = try unsafe interface.identifier.unsafeInvoke(on: watch)?.uuidString,
                  let phoneID = try unsafe interface.identifier.unsafeInvoke(on: phone)?.uuidString else { return nil }
            return try SimulatorInventorySnapshot.Pair(identifier: identifier, watch: watchID, phone: phoneID,
                                                        isActive: unsafe messages.active.unsafeInvoke(on: object))
        }
        return SimulatorInventorySnapshot(devices: devices, pairs: pairs)
    }

    func readCatalog() throws -> SimulatorCatalog.Snapshot {
        let context = try open().context
        var deviceTypes: [(object: AnyObject, type: SimulatorCatalog.DeviceType)] = []
        for object in try unsafe interface.supportedDeviceTypes.unsafeInvoke(on: context) {
            guard let identifier = try unsafe interface.deviceTypeIdentifier.unsafeInvoke(on: object) else { continue }
            deviceTypes.append((object, SimulatorCatalog.DeviceType(
                identifier: identifier,
                name: try unsafe interface.deviceTypeName.unsafeInvoke(on: object) ?? identifier,
                productFamily: Int(try unsafe interface.productFamily.unsafeInvoke(on: object)))))
        }
        var runtimes: [SimulatorCatalog.Runtime] = []
        var runtimeObjects: [String: AnyObject] = [:]
        var supported: [String: Set<String>] = [:]
        for runtime in try unsafe interface.supportedRuntimes.unsafeInvoke(on: context) {
            guard let identifier = try unsafe interface.runtimeIdentifier.unsafeInvoke(on: runtime),
                  runtimeObjects[identifier] == nil,
                  let object = try unsafe interface.systemRuntime.unsafeInvoke(on: context, identifier),
                  try unsafe interface.runtimeAvailable.unsafeInvoke(on: object) else { continue }
            // Creation uses the system policy even when simctl receives another build's bundle path.
            runtimes.append(SimulatorCatalog.Runtime(
                identifier: identifier, name: try unsafe interface.runtimeName.unsafeInvoke(on: object) ?? identifier,
                buildVersion: try unsafe interface.runtimeBuildVersion.unsafeInvoke(on: object)))
            runtimeObjects[identifier] = object
            supported[identifier] = Set(try deviceTypes.filter {
                try unsafe interface.runtimeSupportsDeviceType.unsafeInvoke(on: object, $0.object)
            }.map(\.type.identifier))
        }
        let typeObjects = Dictionary(deviceTypes.map { ($0.type.identifier, $0.object) }) { first, _ in first }
        return SimulatorCatalog.Snapshot(deviceTypes: deviceTypes.map(\.type), runtimes: runtimes,
                                         supportedDeviceTypes: supported) { watchType, watchRuntime, phoneType, phoneRuntime in
            guard let watchType = typeObjects[watchType], let watchRuntime = runtimeObjects[watchRuntime],
                  let phoneType = typeObjects[phoneType], let phoneRuntime = runtimeObjects[phoneRuntime] else {
                return false
            }
            // Pairing validation errors mean the pair is unavailable.
            return (try? unsafe interface.testPossiblePairing.unsafeInvoke(
                on: interface.devicePairClass as AnyObject, watchType, watchRuntime, phoneType, phoneRuntime)) != nil
        }
    }

    func observe(_ handler: @escaping @MainActor @Sendable () -> Void) throws -> UInt64 {
        let block: CoreSimulatorInterface.NotificationHandler = { notification in
            switch notification["notification"] as? String {
            case "device_state", "device_added", "device_removed", "device_renamed", "device_runtime_changed", "runtime_policy_changed": break
            default: return
            }
            MainActor.assumeIsolated { handler() }
        }
        return try unsafe interface.registerHandler.unsafeInvoke(on: open().object, DispatchQueue.main, block)
    }

    /// Nothing waits for a registration to leave, so its failure can only be logged.
    func stopObservingReportingFailure(_ token: UInt64) {
        do { try unsafe interface.unregisterHandler.unsafeInvoke(on: open().object, token) }
        catch { hostLog("Could not unregister simulator notifications: \(error.localizedDescription)") }
    }
}

/// An uninitialized instance for an Objective-C initializer, which consumes it. A request makes it on the worker just
/// before that, so that no request that never runs has one to dispose of.
private func allocate(_ type: AnyClass) -> AnyObject? {
    (type as? NSObject.Type)?.perform(NSSelectorFromString("alloc"))?.takeRetainedValue()
}

/// Owns a device's private CoreSimulator context and set on its channel worker.
///
/// Release waits for device holders and requests before cancelling the XPC connection and the profile
/// monitor's directory sources and clearing the set's context, devices, and pairs. SimulatorKit needs
/// the set for as long as it holds the device.
/// Cancellation returns held lookups, but bridge calls occupy the bridge worker until they return.
private final class NativeDeviceClient: @unchecked Sendable {
    struct OpenedDevice: @unchecked Sendable {
        let object: AnyObject
        let context: AnyObject
        let record: SimulatorDeviceRecord
        // These come from the set, so they are read while the device still has it.
        let logPath: String?
        let memoryWarningFilePath: String?
        let dataPath: String?
    }

    private struct Connection: @unchecked Sendable {
        var object: xpc_connection_t?
        var deviceWasDeleted = false
        var hasEnded = false
    }

    let channel: SimulatorDeviceChannel
    /// The channel of the device's requests that its guest answers, which also send to what this has open.
    let bridge: SimulatorDeviceChannel
    private let identifier: String
    private let address: DeviceSetAddress
    private let interface: CoreSimulatorInterface
    private let onEnd: @Sendable (NativeDeviceClient, _ deviceWasDeleted: Bool) -> Void
    private let events: DispatchQueue
    private let connection = Mutex(Connection())
    private var opened: (context: AnyObject, set: AnyObject, device: AnyObject, toolPath: String?)?
    /// Set on the worker, and read from the bridge worker too.
    private let isReleased = Atomic(false)

    init(identifier: String, address: DeviceSetAddress, channel: SimulatorDeviceChannel, bridge: SimulatorDeviceChannel,
         interface: CoreSimulatorInterface, onEnd: @escaping @Sendable (NativeDeviceClient, _ deviceWasDeleted: Bool) -> Void) {
        self.identifier = identifier
        self.address = address
        self.channel = channel
        self.bridge = bridge
        self.interface = interface
        self.onEnd = onEnd
        events = DispatchQueue(label: "dev.lynnswap.NeoSimulator.device-client.\(identifier)", qos: .userInitiated,
                               autoreleaseFrequency: .workItem)
    }

    /// Opens once, and what a call opened after its caller stopped waiting stays for the next. Answers nil, with nothing
    /// left open, if the set does not hold the device.
    func open() throws -> OpenedDevice? {
        if let opened { return try read(opened.device, context: opened.context, toolPath: opened.toolPath) }
        // A request that was waiting when this client ended belongs to no one who could release what it opened.
        guard !isReleased.load(ordering: .acquiring) else { throw DeviceIOError.unavailable("simulator-runtime", "The device's connection to CoreSimulator ended while it opened.") }
        guard let uuid = NSUUID(uuidString: identifier) else { return nil }
        guard let allocated = allocate(interface.serviceClass) else {
            throw DeviceIOError.unavailable("simulator-runtime", "Could not allocate the device's connection to CoreSimulator.")
        }
        let context = try unsafe interface.makeContext.unsafeInvoke(on: allocated, address.developerDirectory, 0)
        var set: AnyObject?
        do {
            guard let endpoint = try unsafe interface.serviceConnection.unsafeInvoke(on: context) as? xpc_connection_t else {
                throw DeviceIOError.unavailable("simulator-runtime", "CoreSimulator gave the device no connection.")
            }
            connection.withLock { $0 = Connection(object: endpoint) }
            let ended = ObjectIdentifier(endpoint)
            let handler: CoreSimulatorInterface.ConnectionEndHandler = { [weak self] _ in self?.connectionEnded(ended) }
            try unsafe interface.setConnectionEndHandler.unsafeInvoke(on: context, handler)
            let object: AnyObject
            if let path = address.path {
                object = try unsafe interface.deviceSetWithPath.unsafeInvoke(on: context, path)
            } else {
                object = try unsafe interface.defaultDeviceSet.unsafeInvoke(on: context)
            }
            set = object
            try watchForDeletion(uuid, in: object)
            let toolPath = address.path == nil ? nil : try unsafe interface.setPath.unsafeInvoke(on: object) ?? address.path
            guard let device = try unsafe interface.devicesByUDID.unsafeInvoke(on: object)[uuid],
                  let read = try read(device as AnyObject, context: context, toolPath: toolPath) else {
                close(context, set: object)
                return nil
            }
            opened = (context, object, device as AnyObject, toolPath)
            return read
        } catch {
            close(context, set: set)
            throw error
        }
    }

    /// Throws once the connection has ended or the client has let go of it, from either of the device's workers.
    /// CoreSimulator answers a message to a device whose context is gone as though nothing had failed, so a request after
    /// the end must not reach it.
    func checkConnected() throws {
        guard !isReleased.load(ordering: .acquiring), !connection.withLock({ $0.hasEnded }) else {
            throw DeviceIOError.unavailable("simulator-runtime", "The simulator's connection to CoreSimulator has ended, so this request was not sent.")
        }
    }

    /// Refuses requests from now on, and lets go of what is open once neither of the device's workers holds a call that
    /// can still send to it. Nothing waits for it.
    nonisolated func release() {
        isReleased.store(true, ordering: .releasing)
        // A cleanup runs once its worker's call has returned and before the requests waiting there, so the bridge's
        // call has returned before the set is emptied, and the device's own call before that.
        bridge.cleanUp("finish the guest's requests to the device") { [self] in
            channel.cleanUp("release the device's connection to CoreSimulator") { [self] in
                guard let opened else { return }
                self.opened = nil
                close(opened.context, set: opened.set)
            }
        }
    }

    private func read(_ device: AnyObject, context: AnyObject, toolPath: String?) throws -> OpenedDevice? {
        try SimulatorDeviceRecord(device, deviceSetPath: toolPath, interface: interface).map {
            OpenedDevice(object: device, context: context, record: $0, logPath: try unsafe interface.logPath.unsafeInvoke(on: device),
                         memoryWarningFilePath: try unsafe interface.memoryWarningFilePath.unsafeInvoke(on: device),
                         dataPath: try unsafe interface.dataPath.unsafeInvoke(on: device))
        }
    }

    /// Only a removal that the set itself shows ends a client. It cannot be told from a failed read or a shorter list.
    private func watchForDeletion(_ uuid: NSUUID, in set: AnyObject) throws {
        let block: CoreSimulatorInterface.NotificationHandler = { [weak self, weak set, interface] notification in
            guard notification["notification"] as? String == "device_removed", let self, let set,
                  let devices = try? unsafe interface.devicesByUDID.unsafeInvoke(on: set), devices[uuid] == nil else { return }
            self.connection.withLock { connection in
                connection.deviceWasDeleted = true
                if let object = connection.object { xpc_connection_cancel(object) }
            }
        }
        _ = try unsafe interface.registerHandler.unsafeInvoke(on: set, events, block)
    }

    private func connectionEnded(_ ended: ObjectIdentifier) {
        let deviceWasDeleted = connection.withLock { connection -> Bool? in
            guard connection.object.map(ObjectIdentifier.init) == ended else { return nil }
            connection.hasEnded = true
            return connection.deviceWasDeleted
        }
        if let deviceWasDeleted { onEnd(self, deviceWasDeleted) }
    }

    /// Retires a private context on its worker. Drop the callback before cancelling because the client is already retiring.
    private func close(_ context: AnyObject, set: AnyObject?) {
        let endpoint = connection.withLock { connection in
            defer { connection = Connection() }
            return connection.object
        }
        do { try unsafe interface.setConnectionEndHandler.unsafeInvoke(on: context, nil) }
        catch { hostLog("Could not clear a device connection's handler: \(error.localizedDescription)") }
        if let endpoint { xpc_connection_cancel(endpoint) }
        do { try cancelProfileMonitoring(in: context) }
        catch { hostLog("Could not cancel a device's profile monitoring: \(error.localizedDescription)") }
        if let set { letGo(of: set) }
    }

    /// The sources retain their monitor after the context goes away. Their cancellation handlers close the directory
    /// descriptors and remove the sources on the monitor's queue.
    private func cancelProfileMonitoring(in context: AnyObject) throws {
        guard let monitor = try unsafe interface.profileMonitor.unsafeInvoke(on: context) else { return }
        let queue = try unsafe interface.profileMonitorQueue.unsafeInvoke(on: monitor)
        try queue.sync {
            let parents = try unsafe interface.parentMonitorSources.unsafeInvoke(on: monitor)
            let leaves = try unsafe interface.leafMonitorSources.unsafeInvoke(on: monitor)
            for source in parents + leaves { source.cancel() }
        }
    }

    /// Empties this client's own set after cancelling its connection. Removing only changes its maps and tells its handlers:
    /// CoreSimulatorService hears nothing of it, and neither does any other context's set.
    private func letGo(of set: AnyObject) {
        do {
            for device in try unsafe interface.devicesByUDID.unsafeInvoke(on: set).allValues {
                try unsafe interface.removeDevice.unsafeInvoke(on: set, device as AnyObject)
            }
            for pair in try unsafe interface.devicePairsByUUID.unsafeInvoke(on: set).allValues {
                try unsafe interface.removeDevicePair.unsafeInvoke(on: set, pair as AnyObject)
            }
            try unsafe interface.setServiceContext.unsafeInvoke(on: set, nil)
        } catch { hostLog("Could not release a device's connection to CoreSimulator: \(error.localizedDescription)") }
    }
}
