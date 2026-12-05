import Foundation
import NeoSimulatorDeviceIO
import NeoSimulatorHostSupport
import NeoSimulatorKit
import NeoSimulatorPresentationAdapters
import Observation

package struct SimulatorScreenRestoration: Equatable {
    package enum Presentation: String {
        case hidden, compact, main
        package var restorationOrder: Int {
            switch self { case .hidden: 0; case .compact: 1; case .main: 2 }
        }
    }
    package let device: SimulatorDeviceIdentifier
    package let xcodeURL: URL
    package let presentation: Presentation
    package var deviceID: DeviceInventoryID { .simulator(udid: device.identifier, deviceSetPath: device.deviceSetPath) }

    package var url: URL {
        var items = [URLQueryItem(name: "udid", value: device.identifier),
                     URLQueryItem(name: "xcode", value: xcodeURL.path),
                     URLQueryItem(name: "presentation", value: presentation.rawValue)]
        if let path = device.deviceSetPath { items.append(URLQueryItem(name: "deviceSetPath", value: path)) }
        return URL(string: "neosimulator://restore-screen")!.appending(queryItems: items)
    }

    package init(device: SimulatorDeviceIdentifier, xcodeURL: URL, presentation: Presentation) {
        self.device = device
        self.xcodeURL = xcodeURL
        self.presentation = presentation
    }

    package init?(url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let udid = items.first(where: { $0.name == "udid" })?.value,
              let xcode = items.first(where: { $0.name == "xcode" })?.value,
              let name = items.first(where: { $0.name == "presentation" })?.value,
              let presentation = Presentation(rawValue: name) else { return nil }
        self.init(device: SimulatorDeviceIdentifier(udid, deviceSetPath: items.first(where: { $0.name == "deviceSetPath" })?.value),
                  xcodeURL: URL(fileURLWithPath: xcode, isDirectory: true), presentation: presentation)
    }
}

@MainActor @Observable
package final class UIFrameworkSettings {
    package static let preferenceKey = "UIFrameworkXcodePath"
    private let defaults: UserDefaults
    private let selectionAtLaunch: URL?
    package private(set) var selectedXcodeURL: URL?
    package private(set) var installations: [SimulatorXcode] = []
    package private(set) var isLoading = false
    package private(set) var issue: String?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private let discover: () async throws -> [SimulatorXcode]

    package static func selection(in defaults: UserDefaults) -> URL? {
        defaults.string(forKey: preferenceKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    package init(defaults: UserDefaults = .standard, discover: @escaping () async throws -> [SimulatorXcode]) {
        self.defaults = defaults
        self.discover = discover
        let selection = Self.selection(in: defaults)
        selectedXcodeURL = selection
        selectionAtLaunch = selection
    }

    package var needsRestart: Bool { selectedXcodeURL != selectionAtLaunch }

    package func select(_ url: URL?) {
        selectedXcodeURL = url
        if let url { defaults.set(url.path, forKey: Self.preferenceKey) }
        else { defaults.removeObject(forKey: Self.preferenceKey) }
    }

    package func reload() {
        guard loading == nil else { return }
        isLoading = true
        issue = nil
        loading = Task { [weak self, discover] in
            defer { self?.isLoading = false; self?.loading = nil }
            do {
                let installations = try await discover()
                try Task.checkCancellation()
                self?.installations = installations
            } catch is CancellationError {}
            catch { self?.issue = error.localizedDescription }
        }
    }

    isolated deinit { loading?.cancel() }
}

package protocol SimulatorManagerSource: DeviceStateSource {
    func status() async throws -> SimulatorHostStatus
    func beginSession() async throws
    func endSession() async throws
    func xcodeURL(forDevice deviceID: DeviceInventoryID) async throws -> URL
    func installedXcodes() async throws -> [SimulatorXcode]
    func selectHost(_ host: SimulatorHost, xcodeURL: URL?) async throws
    func openDeviceHub(xcodeURL: URL, requestURL: URL?) async throws
    func deviceHubDidExit(xcodeURL: URL) async throws
    nonisolated func makeScreenOpenRequest(for deviceID: DeviceInventoryID) -> SimulatorScreenOpenRequest
    func openDevice(_ request: SimulatorScreenOpenRequest, xcodeURL: URL?, bootIfNeeded: Bool) async throws
    func closeDevice(_ deviceID: DeviceInventoryID, keepingDeviceRunning: Bool) async throws
    func creationCatalog() async throws -> SimulatorCreationContext
    func creationCatalog(for deviceID: DeviceInventoryID) async throws -> SimulatorCreationContext
    func createSimulator(named name: String, deviceType: String, runtime: String, context: SimulatorCreationContext) async throws -> String
    func pairSimulators(watch: String, phone: String, context: SimulatorCreationContext) async throws
    func manage(_ action: DeviceManagementAction, devices: [InventoryDevice],
                preparingDisplay: (@isolated(any) @Sendable (InventoryDevice) async throws -> Void)?) async -> DeviceManagementReport
    func restore() async throws
    func synchronizeXcodeConnections() async throws -> Bool
    func quitRenderer(keepingDevicesRunning: Bool?) async throws
}

extension SimulatorHostController: SimulatorManagerSource {}

@MainActor @Observable
package final class SimulatorManagerModel {
    @ObservationIgnored private let controller: any SimulatorManagerSource
    package private(set) var status: SimulatorHostStatus?
    /// The devices the registry lists, as the inventory last described them.
    package var inventory: [InventoryDevice] { registry.devices.map(\.inventory) }
    /// DeviceKit's sidebar Active values in this process; a device without one is unknown.
    package private(set) var activeStates = DeviceActiveStates()
    package var devices: [SimulatorHostDevice] {
        inventory.compactMap { item in
            guard case .simulator(let device) = item, device.isAvailable else { return nil }
            return device
        }
    }
    package var managingDeviceIDs: Set<DeviceInventoryID> {
        Set(managementRequests.values.flatMap(\.identifiers))
    }
    private struct ManagementRequest {
        package let action: DeviceManagementAction?
        package let identifiers: Set<DeviceInventoryID>
        package var task: Task<Void, Never>?
        var isHostPairing: Bool { action == .pair && identifiers.allSatisfy { !$0.isSimulator } }
    }
    private var managementRequests: [UUID: ManagementRequest] = [:]
    package private(set) var isBusy = false
    /// Whether queued work holds later edits of every device. A running device's screen that is attaching does not.
    package private(set) var holdsAllEdits = false
    /// The devices whose later edits queued work holds.
    private var heldEditDeviceIDs: Set<DeviceInventoryID> = []
    /// The devices that queued work concerns, including one whose screen is only attaching.
    package private(set) var queuedDeviceIDs: Set<DeviceInventoryID> = []
    package private(set) var activity = ""
    package var globalActivity: String? { runningOperation?.activity }
    package var progressingDeviceIDs: Set<DeviceInventoryID> {
        managingDeviceIDs.union(openingDeviceIDs).union(queuedDeviceIDs)
    }
    /// Failures that affect the device inventory or its shared connections.
    package private(set) var backgroundIssue: String?

    /// Automatic failures that belong to this device, independent of which pane currently shows it.
    package func backgroundIssue(for identifier: DeviceInventoryID) -> String? {
        guard let device = registry.device(for: identifier) else { return nil }
        var messages: [String] = []
        if device.canInspectBackgroundServices, let issue = serviceProfileIssues[identifier] {
            messages.append(issue)
        }
        if devicePostures[identifier]?.state == .failed {
            messages.append("Posture controls for \(device.inventory.name) are unavailable. Retry to reconnect.")
        }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
    /// Failed automatic applications stay visible until that device stops or its profile applies successfully.
    private var serviceProfileIssues: [DeviceInventoryID: String] = [:]
    /// What is known of each device, which this process's screens also use.
    package let registry: DeviceRegistry
    package let selection = ManagerSelection()
    package let serviceProfiles: ServiceProfileStore
    /// The logins that a person saved for apps.
    package let logins: LoginStore
    @ObservationIgnored private var bootTracker = SimulatorBootTracker()
    /// Profile edits and retries waiting for management, by the profile whose selection must remain unchanged.
    @ObservationIgnored private var pendingServiceProfiles: [DeviceInventoryID: UUID] = [:]
    package private(set) var devicePostures: [DeviceInventoryID: DevicePostureModel] = [:]
    @ObservationIgnored private var postureStarts: [DeviceInventoryID: Task<Void, Never>] = [:]
    @ObservationIgnored private var postureStops: [DeviceInventoryID: Task<Void, Never>] = [:]
    @ObservationIgnored private var openDeviceScreens: Set<DeviceInventoryID> = []
    @ObservationIgnored private let makeDevicePosture: @MainActor (DeviceInventoryID) -> DevicePostureModel
    package let frameworks: UIFrameworkSettings
    @ObservationIgnored package var onError: ((any Error) -> Void)?
    @ObservationIgnored package var onDeviceOpenRequested: ((DeviceInventoryID) -> Void)?
    @ObservationIgnored package var onScreenOpenFailure: ((DeviceInventoryID, any Error) -> Void)?
    @ObservationIgnored package var onOpenRemoteDevice: ((CoreDeviceDevice) async throws -> Void)?
    @ObservationIgnored package var onStopRemoteDevice: ((CoreDeviceDevice) async throws -> Void)?
    @ObservationIgnored package var requestHostPreferenceAccess: (() async throws -> Void)?
    @ObservationIgnored package var retryDeviceObservation: (@MainActor () async -> Void)?
    @ObservationIgnored package var beforeStoppingScreens: (() async throws -> Void)?
    @ObservationIgnored package var beforeManagingRemoteDevices: ((Set<DeviceInventoryID>) async throws -> Void)?
    @ObservationIgnored package var beforeManagingSimulators: ((DeviceManagementAction, [InventoryDevice]) async throws -> Void)?
    @ObservationIgnored package var afterManagingSimulators: ((DeviceManagementAction, [InventoryDevice]) async throws -> Void)?
    package private(set) var isRefreshingInventory = false
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var statusRefreshTask: Task<Void, Never>?
    private var statusIssue: (any Error)?
    private var observationIssue: String?
    private var activeStateIssue: String?
    private var processObservationIssue: String?
    package var isRemoteInventoryComplete: Bool { registry.inventoryIssues.allSatisfy { $0.source != .coreDevice } }
    @ObservationIgnored private var synchronizing = false
    @ObservationIgnored private var synchronizationRequested = false
    @ObservationIgnored private var connectionRetry: Task<Void, Never>?
    @ObservationIgnored private var connectionRetryDelay: Duration = .seconds(1)
    @ObservationIgnored private var pendingInventorySources: Set<DeviceInventorySource> = []
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var pendingDeviceHubExits: Set<URL> = []
    /// The wait for accepted work that the first step of a quit starts and later steps join, until the quit is cancelled.
    @ObservationIgnored private var quitPreparation: Task<(any Error)?, Never>?
    /// How long accepted work has before a quit stops it. Nil uses `TerminationTimeout`.
    @ObservationIgnored package var terminationLimit: Duration?
    /// How long what quitting stopped has to finish.
    @ObservationIgnored package var terminationGrace = DeviceOperationLimit.terminationGrace
    @ObservationIgnored package var uninterruptedCommands = UninterruptedCommands.shared
    @ObservationIgnored private var operationTask: Task<Void, Never>?
    private struct PendingOperation {
        package let id = UUID()
        package let activity: String
        /// The device whose changes this follows and holds; nil means every device's.
        package let deviceID: DeviceInventoryID?
        package let openDevice: SimulatorScreenOpenRequest?
        /// Whether the open only attaches the screen, without booting, if the device is running when the queue admits it.
        /// Other opens and settings that do not depend on the connection can run alongside it.
        package var attachesRunningDevice = false
        /// The accepted changes that this must follow.
        package var followsWrites: [Task<Void, any Error>] = []
        /// Receives whether the admitted open only attaches.
        package let run: @MainActor (_ attaches: Bool) async throws -> Void
    }
    /// A change accepted for one device, which runs in that device's order.
    private struct AcceptedWrite {
        package let write: DeviceWrite
        package let activity: String
        package let deviceID: DeviceInventoryID
    }
    @ObservationIgnored private var acceptedWrites: [AcceptedWrite] = []
    /// Changes that a quit stopped before their turn.
    @ObservationIgnored private var abandonedWrites: Set<UUID> = []
    /// Accepted operations that have not ended, with what waits for them.
    @ObservationIgnored private var unfinishedOperations: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    package private(set) var openingDeviceIDs: Set<DeviceInventoryID> = []
    private struct ActiveDeviceOperation {
        package let id: UUID
        /// The screen open that this operation is, which can be cancelled.
        package let request: SimulatorScreenOpenRequest?
        package var task: Task<Void, any Error>?
        package let activity: String
        package let attaches: Bool
    }
    @ObservationIgnored private var activeDeviceOperations: [DeviceInventoryID: ActiveDeviceOperation] = [:]
    @ObservationIgnored private var pendingOperations: [PendingOperation] = []
    private var runningOperation: PendingOperation?
    @ObservationIgnored private var operationsChanged: CheckedContinuation<Void, Never>?

    package func cancelOpening(_ identifier: DeviceInventoryID) {
        pendingOperations.removeAll { operation in
            guard operation.openDevice?.deviceID == identifier else { return false }
            operation.openDevice?.cancel()
            finishOperation(operation.id)
            return true
        }
        if let active = activeDeviceOperations[identifier], let request = active.request, let task = active.task {
            request.cancel()
            task.cancel()
        } else { openingDeviceIDs.remove(identifier) }
        // A withdrawn open can uncover an operation that may run beside the attaching screen.
        resumeOperations()
    }

    package func cancelPendingOpens() {
        for identifier in openingDeviceIDs { cancelOpening(identifier) }
    }

    package func cancelPendingSimulatorOpens() {
        for identifier in openingDeviceIDs where identifier.isSimulator { cancelOpening(identifier) }
    }

    package init(rendererApplicationURL: URL,
         presentSimulator: (@MainActor @Sendable (SimulatorPresentationContext) async throws -> Void)? = nil,
        deviceHubCompanions: DeviceHubCompanions? = nil,
         serviceProfiles: ServiceProfileStore = ServiceProfileStore(), logins: LoginStore = LoginStore()) {
        let controller = SimulatorHostController(
            rendererApplicationURL: rendererApplicationURL, presentSimulator: presentSimulator,
            deviceHubCompanions: deviceHubCompanions)
        self.controller = controller
        makeDevicePosture = { DevicePostureModel(deviceID: $0) }
        frameworks = UIFrameworkSettings { try await controller.installedXcodes() }
        registry = DeviceRegistry(source: controller)
        self.serviceProfiles = serviceProfiles
        self.logins = logins
        followServiceProfiles()
    }

    package init(source: any SimulatorManagerSource,
         makeDevicePosture: @escaping @MainActor (DeviceInventoryID) -> DevicePostureModel = { DevicePostureModel(deviceID: $0) },
         serviceProfiles: ServiceProfileStore = ServiceProfileStore(), logins: LoginStore = LoginStore()) {
        controller = source
        self.makeDevicePosture = makeDevicePosture
        frameworks = UIFrameworkSettings { try await source.installedXcodes() }
        registry = DeviceRegistry(source: source)
        self.serviceProfiles = serviceProfiles
        self.logins = logins
        followServiceProfiles()
    }

    /// The profiles own the categories, which the devices read and change.
    private func followServiceProfiles() {
        registry.backgroundServiceCatalog = serviceProfiles.catalog
        serviceProfiles.didChange = { [weak self] requiresApplication in
            guard let self else { return }
            self.registry.backgroundServiceCatalog = self.serviceProfiles.catalog
            // Returning to a profile later must not revive an edit from before the choice changed.
            self.pendingServiceProfiles = self.pendingServiceProfiles.filter {
                self.serviceProfiles.resolvedProfile(for: $0.key)?.id == $0.value
            }
            for device in self.inventory where device.canInspectBackgroundServices && requiresApplication(device.id) {
                self.pendingServiceProfiles[device.id] = self.serviceProfiles.resolvedProfile(for: device.id)?.id
            }
            self.applyPendingServiceProfiles()
        }
    }

    package func start() {
        Task { await refreshRemoteInventory() }
        perform("Loading devices…") {
            do {
                try await self.requestHostPreferenceAccess?()
                try await self.controller.beginSession()
            }
            catch {
                self.status = try? await self.controller.status()
                throw error
            }
            let status = try await self.controller.status()
            self.status = status
        }
    }

    package func select(_ host: SimulatorHost, xcodeURL: URL? = nil) {
        perform("Switching simulator app…") {
            try await self.requestHostPreferenceAccess?()
            if host == .deviceHub {
                self.registry.stopReading()
                defer { if !self.stopping { self.registry.resumeReading() } }
                try await self.beforeStoppingScreens?()
                try await self.controller.selectHost(host, xcodeURL: xcodeURL)
            } else {
                try await self.controller.selectHost(host, xcodeURL: xcodeURL)
            }
        }
    }

    package func openDeviceHub(xcodeURL: URL, requestURL: URL? = nil) {
        guard !stopping else { return }
        perform("Opening Device Hub…") {
            try await self.requestHostPreferenceAccess?()
            self.registry.stopReading()
            defer { if !self.stopping { self.registry.resumeReading() } }
            try await self.beforeStoppingScreens?()
            try await self.controller.openDeviceHub(xcodeURL: xcodeURL, requestURL: requestURL)
        }
    }

    package func deviceHubDidExit(xcodeURL: URL) {
        pendingDeviceHubExits.insert(xcodeURL)
        guard !stopping else { return }
        perform("Resuming simulator display…") {
            guard !self.stopping, self.pendingDeviceHubExits.remove(xcodeURL) != nil else { return }
            try await self.controller.deviceHubDidExit(xcodeURL: xcodeURL)
        }
    }

    package func artworkXcodeURLs(for device: InventoryDevice) async -> [URL] {
        if case .simulator(let simulator) = device {
            if let owner = simulator.ownerXcodeURL { return [owner] }
            if let url = try? await controller.xcodeURL(forDevice: device.id) { return [url] }
            return []
        }
        return (try? await controller.installedXcodes())?.map(\.url) ?? []
    }

    package func openDevice(_ identifier: DeviceInventoryID, revealingInMainWindow: Bool = true) {
        guard !stopping, !openingDeviceIDs.contains(identifier) else { return }
        if revealingInMainWindow { onDeviceOpenRequested?(identifier) }
        openingDeviceIDs.insert(identifier)
        let request = controller.makeScreenOpenRequest(for: identifier)
        enqueue(PendingOperation(activity: "Opening simulator…", deviceID: identifier, openDevice: request,
                                 attachesRunningDevice: true) { attaches in
                do { try await self.controller.openDevice(request, xcodeURL: nil, bootIfNeeded: !attaches) } catch {
                    self.onScreenOpenFailure?(identifier, error); throw error
                }
            try Task.checkCancellation()
            await self.deviceScreenDidConnect(identifier)
        })
    }

    package func restoreScreen(_ restoration: SimulatorScreenRestoration,
                       present: @escaping @MainActor () async throws -> Void) {
        guard !stopping else { return }
        if restoration.presentation == .main { onDeviceOpenRequested?(restoration.deviceID) }
        openingDeviceIDs.insert(restoration.deviceID)
        let request = controller.makeScreenOpenRequest(for: restoration.deviceID)
        perform("Restoring simulator…", device: restoration.deviceID, openDevice: request) {
            await self.refreshCatalog()
            try await self.controller.openDevice(request, xcodeURL: restoration.xcodeURL, bootIfNeeded: true)
            try Task.checkCancellation()
            await self.deviceScreenDidConnect(restoration.deviceID)
            try await present()
        }
    }

    package func closeDevice(_ identifier: DeviceInventoryID, keepingDeviceRunning: Bool, after finishing: Task<Void, any Error>) {
        // Accept the close before waiting, so a later open cannot overtake it.
        perform("Closing simulator…", device: identifier) {
            await self.stopDevicePosture(for: identifier)
            // The screen is already gone, so the device closes even when its cleanup failed, which is reported then.
            let cleanup = await finishing.result
            do { try await self.controller.closeDevice(identifier, keepingDeviceRunning: keepingDeviceRunning) }
            catch {
                guard case .failure(let cleanupError) = cleanup else { throw error }
                throw SimulatorError.operation([error.localizedDescription, cleanupError.localizedDescription].joined(separator: "\n"))
            }
            try cleanup.get()
        }
    }

    package func openScreen(for device: InventoryDevice, revealingInMainWindow: Bool = true) {
        guard !stopping, !managingDeviceIDs.contains(device.id) else { return }
        switch device {
        case .simulator(let simulator): openDevice(simulator.inventoryID, revealingInMainWindow: revealingInMainWindow)
        case .remote:
            if revealingInMainWindow { onDeviceOpenRequested?(device.id) }
            perform("Opening device screen…", device: device.id) {
                guard !self.managingDeviceIDs.contains(device.id),
                      case .remote(let current)? = self.inventory.first(where: { $0.id == device.id }) else { return }
                try await self.onOpenRemoteDevice?(current)
            }
        }
    }

    package func canStopScreenSharing(_ device: InventoryDevice) -> Bool {
        guard case .remote = device else { return false }
        return openDeviceScreens.contains(device.id) && !holdsAllEdits
            && !queuedDeviceIDs.contains(device.id) && !managingDeviceIDs.contains(device.id)
    }

    package func stopScreenSharing(for device: InventoryDevice) {
        guard canStopScreenSharing(device), case .remote(let remote) = device else { return }
        perform("Stopping screen sharing…", device: device.id) {
            try await self.onStopRemoteDevice?(remote)
        }
    }

    package func setOpenDeviceScreens(_ identifiers: Set<DeviceInventoryID>) {
        openDeviceScreens = identifiers
        reconcileDevicePostures()
    }

    package func deviceScreenDidConnect(_ identifier: DeviceInventoryID) async {
        guard openDeviceScreens.contains(identifier), devicePostures[identifier]?.state == .failed else { return }
        await stopDevicePosture(for: identifier)
        reconcileDevicePostures()
    }

    private func reconcileDevicePostures() {
        for identifier in Array(devicePostures.keys) where !openDeviceScreens.contains(identifier) {
            beginStoppingDevicePosture(for: identifier)
        }
        for identifier in openDeviceScreens { observeDevicePosture(for: identifier) }
    }

    private func observeDevicePosture(for identifier: DeviceInventoryID) {
        guard !stopping, !isBusy, !managingDeviceIDs.contains(identifier),
              postureStops[identifier] == nil, devicePostures[identifier] == nil,
              let device = inventory.first(where: { $0.id == identifier }),
              DevicePostureModel.canInspect(capabilities: device.capabilities) else { return }
        let posture = makeDevicePosture(identifier)
        devicePostures[identifier] = posture
        postureStarts[identifier] = Task { [weak self, posture] in
            do { try await posture.start() }
            catch is CancellationError {}
            catch {
                if self?.devicePostures[identifier] === posture {
                    NSLog("NeoSimulator posture observation: %@", String(describing: error))
                }
            }
        }
    }

    /// Retire the old owner synchronously, then drain its observation and commands
    /// before allowing another owner for the same screen identity.
    private func beginStoppingDevicePosture(for identifier: DeviceInventoryID) {
        guard postureStops[identifier] == nil,
              let posture = devicePostures.removeValue(forKey: identifier) else { return }
        let starting = postureStarts.removeValue(forKey: identifier)
        starting?.cancel()
        postureStops[identifier] = Task { [weak self, posture] in
            await posture.stop()
            await starting?.value
            guard let self else { return }
            self.postureStops.removeValue(forKey: identifier)
            self.reconcileDevicePostures()
        }
    }

    private func stopDevicePosture(for identifier: DeviceInventoryID) async {
        beginStoppingDevicePosture(for: identifier)
        await postureStops[identifier]?.value
    }

    package func stopDevicePostures() async {
        openDeviceScreens.removeAll()
        for identifier in Array(devicePostures.keys) { beginStoppingDevicePosture(for: identifier) }
        for task in Array(postureStops.values) { await task.value }
    }

    package func creationCatalog() async throws -> SimulatorCreationContext {
        try await controller.creationCatalog()
    }

    package func creationCatalog(for deviceID: DeviceInventoryID) async throws -> SimulatorCreationContext {
        try await controller.creationCatalog(for: deviceID)
    }

    package func activePairedDevice(for identifier: DeviceInventoryID) -> SimulatorHostDevice? {
        guard case .simulator(let device)? = inventory.first(where: { $0.id == identifier }),
              device.state == "Booted", let pairedID = device.activePairedDeviceID,
              case .simulator(let paired)? = inventory.first(where: { $0.id == pairedID }) else { return nil }
        return paired
    }

    package func openActivePairedDevice(for identifier: DeviceInventoryID) {
        guard let paired = activePairedDevice(for: identifier) else { return }
        openScreen(for: .simulator(paired))
    }

    package func canAddPairing(for device: SimulatorHostDevice) -> Bool {
        device.isAvailable && (device.productFamily == "iPhone" ||
            (device.productFamily == "Apple Watch" && device.pairIdentifiers.isEmpty))
    }

    /// Device Hub pairs opposite roles exposed by CoreDevice; a Watch can have only one phone.
    package func pairingCandidates(for device: SimulatorHostDevice) -> [SimulatorHostDevice] {
        let feature = "com.apple.coredevice.feature.companiondevicepairing"
        guard canAddPairing(for: device), device.capabilities.contains(feature) else { return [] }
        let family = device.productFamily == "iPhone" ? "Apple Watch" : "iPhone"
        return devices.filter { candidate in
            candidate.productFamily == family && candidate.deviceSetPath == device.deviceSetPath
                && (candidate.productFamily != "Apple Watch" || candidate.pairIdentifiers.isEmpty)
                && candidate.capabilities.contains(feature)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    package func createSimulator(named name: String, deviceType: String, runtime: String,
                         context: SimulatorCreationContext) async throws -> String {
        guard !stopping else { throw CancellationError() }
        let identifier = try await controller.createSimulator(named: name, deviceType: deviceType, runtime: runtime,
                                                               context: context)
        await refreshSimulators()
        return identifier
    }

    package func pairSimulators(watch: String, phone: String, context: SimulatorCreationContext) async throws {
        guard !stopping else { throw CancellationError() }
        try await controller.pairSimulators(watch: watch, phone: phone, context: context)
        await refreshSimulators()
    }

    /// Opens the device's screen, or stops opening it.
    package func toggleScreen(for device: InventoryDevice, revealingInMainWindow: Bool = true) {
        guard canViewScreen(device) else { return }
        if openingDeviceIDs.contains(device.id) { cancelOpening(device.id) }
        else {
            openScreen(for: device, revealingInMainWindow: revealingInMainWindow)
        }
    }

    /// Whether the device's screen can open now, or is opening and can be cancelled.
    package func canViewScreen(_ device: InventoryDevice) -> Bool {
        if openingDeviceIDs.contains(device.id) { return true }
        guard !managingDeviceIDs.contains(device.id) else { return false }
        switch device {
        case .simulator(let simulator):
            return simulator.isAvailable && ["Booted", "Shutdown"].contains(simulator.state)
        case .remote(let remote):
            return !holdsAllEdits && !queuedDeviceIDs.contains(device.id) && remote.isAvailable
                && !remote.needsHostPairing
                && (remote.kind == .virtualMachine || remote.kind == .physical
                    || remote.capabilities.contains("com.apple.coredevice.feature.viewdevicescreen"))
        }
    }

    package func needsHostPairing(_ device: InventoryDevice) -> Bool {
        if case .remote(let remote) = device { remote.needsHostPairing } else { false }
    }

    package func canPairWithHost(_ device: InventoryDevice) -> Bool {
        guard case .remote(let remote) = device, remote.needsHostPairing,
            remote.isAvailable, remote.pairingState != "pairingInProgress"
        else { return false }
        return canManage(.pair, deviceIDs: [device.id])
    }

    /// Owns the pairing operation through cancellation and refreshes the same record even if pairing fails.
    package func pairWithHost(
        _ device: InventoryDevice,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        guard canPairWithHost(device) else { return }
        let request = UUID()
        managementRequests[request] = ManagementRequest(action: .pair, identifiers: [device.id])
        let task = Task {
            defer {
                self.managementRequests.removeValue(forKey: request)
                self.reconcileDevicePostures()
                self.applyPendingServiceProfiles()
            }
            do { try await operation() } catch is CancellationError {} catch { self.onError?(error) }
            await self.refreshRemoteInventory()
        }
        managementRequests[request]?.task = task
    }

    /// Whether `action` applies to this selection, whatever is running now.
    package func supports(_ action: DeviceManagementAction, devices: [InventoryDevice]) -> Bool {
        guard !devices.isEmpty, devices.allSatisfy({ $0.supports(action) }) else { return false }
        switch action {
        case .rename, .clone: return devices.count == 1
        case .pair:
            guard devices.count == 2,
                  case .simulator(let first) = devices[0], case .simulator(let second) = devices[1] else { return false }
            return Set([first.productFamily, second.productFamily]) == Set(["iPhone", "Apple Watch"])
                && first.deviceSetPath == second.deviceSetPath
        default: return true
        }
    }

    package func canManage(_ action: DeviceManagementAction, deviceIDs: Set<DeviceInventoryID>) -> Bool {
        guard !stopping, !deviceIDs.isEmpty else { return false }
        // A background service change spans many launchctl calls; only Force Shut Down may interrupt it.
        guard action == .forceShutdown || !deviceIDs.contains(where: { registry.device(for: $0)?.backgroundServices.isChanging == true }) else { return false }
        let overlapping = managementRequests.values.filter { !$0.identifiers.isDisjoint(with: deviceIDs) }
        // Work on another device does not stop this one, unlike work that concerns every device.
        if overlapping.isEmpty { return !holdsAllEdits && queuedDeviceIDs.isDisjoint(with: deviceIDs) }
        guard action == .forceShutdown, overlapping.count == 1, let shutdown = overlapping.first,
              shutdown.action == DeviceManagementAction.shutdown, deviceIDs.isSubset(of: shutdown.identifiers) else { return false }
        return shutdown.identifiers.allSatisfy(\.isSimulator)
    }

    package func manage(_ action: DeviceManagementAction, devices: [InventoryDevice]) {
        var identifiers = Set<DeviceInventoryID>()
        let targets = devices.filter { identifiers.insert($0.id).inserted }
        guard canManage(action, deviceIDs: identifiers) else { return }
        let request = UUID()
        managementRequests[request] = ManagementRequest(action: action, identifiers: identifiers)
        let task = Task {
            defer {
                self.managementRequests.removeValue(forKey: request)
                self.reconcileDevicePostures()
                self.applyPendingServiceProfiles()
            }
            do {
                let preparesOwnedShutdown = action == .shutdown && targets.allSatisfy {
                    if case .simulator = $0 { true } else { false }
                }
                if action != .forceShutdown && !preparesOwnedShutdown {
                    switch action {
                    case .restart, .erase, .shutdown, .remove, .unpair, .unpairCompanion, .pause:
                        for device in targets where device.supports(action) { await self.stopDevicePosture(for: device.id) }
                    default: break
                    }
                    let remoteIDs = Set(targets.filter { self.managementDisconnectsScreen(action, for: $0) }.map(\.id))
                    if !remoteIDs.isEmpty { try await self.beforeManagingRemoteDevices?(remoteIDs) }
                    try await self.beforeManagingSimulators?(action, targets)
                }
                let preparation: (@isolated(any) @Sendable (InventoryDevice) async throws -> Void)?
                if preparesOwnedShutdown || action == .forceShutdown {
                    preparation = { @MainActor target in
                        if target.supports(action) { await self.stopDevicePosture(for: target.id) }
                        switch target {
                        case .simulator: try await self.beforeManagingSimulators?(action, [target])
                        case .remote: try await self.beforeManagingRemoteDevices?([target.id])
                        }
                    }
                } else { preparation = nil }
                let report = await self.controller.manage(action, devices: targets, preparingDisplay: preparation)
                if action == .remove {
                    for result in report.results where result.error == nil {
                        do { try self.serviceProfiles.removeBinding(for: result.deviceID) }
                        catch { self.onError?(error) }
                    }
                }
                if action == .restart || action == .erase {
                    for result in report.results where result.didStartSimulator {
                        self.registry.device(for: result.deviceID)?.deviceRestarted()
                        self.bootTracker.noteBoot(of: result.deviceID)
                    }
                }
                var presentationError: (any Error)?
                do { try await self.afterManagingSimulators?(action, targets) }
                catch { presentationError = error }
                if !self.stopping {
                    if targets.contains(where: DeviceInventorySource.simulators.includes) {
                        let coreDeviceRead = await self.refreshCatalog()
                        if targets.contains(where: DeviceInventorySource.coreDevice.includes) {
                            await coreDeviceRead?.value
                        }
                    } else { await self.refreshRemoteInventory() }
                }
                let failed = report.results.contains { $0.error != nil }
                if failed || presentationError != nil {
                    self.onError?(DeviceManagementFailure(devices: targets, report: report, presentationError: presentationError))
                }
            } catch { self.onError?(error) }
        }
        managementRequests[request]?.task = task

    }

    private func managementDisconnectsScreen(_ action: DeviceManagementAction, for device: InventoryDevice) -> Bool {
        guard case .remote = device, device.supports(action) else { return false }
        switch action {
        case .shutdown, .forceShutdown, .restart, .erase, .remove, .unpair, .unpairCompanion, .pause: return true
        case .rename, .clone, .start, .resume, .pair: return false
        }
    }

    /// Queues an inspector change for `device`, marks it busy, then invalidates `groups`.
    /// Quit reports a change that has not started as not run.
    package func performInspectorChange(on device: DeviceModel, affecting groups: DeviceStateGroups,
                                operation: @escaping @Sendable (DeviceInspector) async throws -> Void) {
        guard !stopping, !managingDeviceIDs.contains(device.id) else { return }
        let request = UUID()
        managementRequests[request] = ManagementRequest(action: nil, identifiers: [device.id])
        let task = Task {
            defer {
                self.managementRequests.removeValue(forKey: request)
                self.reconcileDevicePostures()
                self.applyPendingServiceProfiles()
            }
            do {
                try await device.inspection.change(affecting: groups, prepare: {
                    if self.stopping { throw QuitOutcome.notRun("The change to \(device.name)") }
                }, perform: operation)
            } catch { self.onError?(InspectorOperationFailure(deviceName: device.name, error: error)) }
            if !self.stopping {
                if DeviceInventorySource.simulators.includes(device.inventory) { await self.refreshCatalog() }
                else { await self.refreshRemoteInventory() }
            }
        }
        managementRequests[request]?.task = task

    }

    /// Whether the Apps inspector's installer can accept applications for the device now.
    package func canInstallApplications(on identifier: DeviceInventoryID) -> Bool {
        guard !stopping, !managingDeviceIDs.contains(identifier) else { return false }
        return inventory.first { $0.id == identifier }?.canInstallApplications == true
    }

    /// Installs applications requested outside the inspector, such as by a screen drop.
    package func installApplications(at urls: [URL], on identifier: DeviceInventoryID) {
        guard canInstallApplications(on: identifier), let device = registry.device(for: identifier) else { return }
        performInspectorChange(on: device, affecting: .applications) { inspector in
            try await SimulatorFileImport.perform(urls) { url, _ in try await inspector.installApplication(at: url) }
        }
    }

    package func restoreDefaults() {
        perform("Restoring original settings…") {
            try await self.requestHostPreferenceAccess?()
            try await self.beforeStoppingScreens?()
            try await self.controller.restore()
        }
    }

    package func refresh() async {
        guard !stopping else { return }
        if isBusy {
            pendingInventorySources = [.simulators, .coreDevice]
            return
        }
        if isRefreshingInventory {
            pendingInventorySources.insert(.simulators)
            await refreshRemoteInventory()
            return
        }
        let coreDeviceRead = await refreshCatalog()
        await coreDeviceRead?.value
    }

    private func refreshSimulators() async {
        guard !stopping else { return }
        if isBusy || isRefreshingInventory {
            pendingInventorySources.insert(.simulators)
            return
        }
        await refreshCatalog()
    }

    package func retryInventory() async {
        guard !stopping else { return }
        if !isRemoteInventoryComplete || observationIssue != nil || activeStateIssue != nil || processObservationIssue != nil {
            async let recovery: Void? = retryDeviceObservation?()
            await refresh()
            _ = await recovery
        } else { await refresh() }
    }

    /// Retries only the automatic work whose failure belongs to the requested device.
    package func retryBackgroundOperations(for identifier: DeviceInventoryID) async {
        guard !stopping else { return }
        if serviceProfileIssues[identifier] != nil {
            pendingServiceProfiles[identifier] = serviceProfiles.resolvedProfile(for: identifier)?.id
            applyPendingServiceProfiles()
        }
        if devicePostures[identifier]?.state == .failed {
            await deviceScreenDidConnect(identifier)
        }
    }

    @discardableResult
    private func refreshCatalog() async -> Task<Void, Never>? {
        if isRefreshingInventory { await withCheckedContinuation { refreshWaiters.append($0) } }
        else { isRefreshingInventory = true }
        defer {
            if refreshWaiters.isEmpty {
                isRefreshingInventory = false
                applyPendingServiceProfiles()
                resumeConnectionSynchronization()
            }
            else { refreshWaiters.removeFirst().resume() }
        }
        guard !stopping else { return nil }
        var coreDeviceRead: Task<Void, Never>
        repeat {
            pendingInventorySources.removeAll()
            // The simulator catalog can publish while CoreDevice reads the metadata it adds to those devices.
            coreDeviceRead = Task.immediate { await refreshRemoteInventory() }
            refreshHostStatus()
            do { try await registry.refresh(.simulators) }
            catch {
                // What is published stays until a read completes, which a cancelled quit starts again.
                pendingInventorySources.insert(.simulators)
                break
            }
            bootTracker.observe(inventory)
            serviceProfileIssues = serviceProfileIssues.filter {
                registry.device(for: $0.key)?.canInspectBackgroundServices == true
            }
            reconcileDevicePostures()
            updateInventoryIssue()
        } while !pendingInventorySources.isEmpty && !stopping
        return coreDeviceRead
    }

    private func refreshPendingRemoteInventory() {
        guard !stopping, pendingInventorySources.remove(.coreDevice) != nil else { return }
        Task.immediate { await refreshRemoteInventory() }
    }

    package func refreshRemoteInventory(snapshot: DeviceInventorySnapshot? = nil) async {
        guard !stopping else { return }
        do { try await registry.refresh(.coreDevice, snapshot: snapshot) }
        catch { return }
        guard !stopping else { return }
        reconcileDevicePostures()
        updateInventoryIssue()
    }

    private func refreshHostStatus() {
        guard statusRefreshTask == nil else { return }
        statusRefreshTask = Task {
            defer { self.statusRefreshTask = nil }
            do {
                let status = try await self.controller.status()
                guard !self.stopping, !Task.isCancelled else { return }
                self.status = status
                self.statusIssue = nil
            } catch {
                guard !self.stopping, !Task.isCancelled else { return }
                self.statusIssue = error
            }
            self.updateInventoryIssue()

        }
    }

    private func updateInventoryIssue() {
        let inventoryIssues = registry.inventoryIssues
        if inventoryIssues.isEmpty, statusIssue == nil, observationIssue == nil, activeStateIssue == nil,
            processObservationIssue == nil
        {
            backgroundIssue = nil
        }
        else {
            let observations = [isRemoteInventoryComplete ? observationIssue : nil, processObservationIssue].compactMap { $0 }
            reportBackgroundError(InventoryReadError(issues: inventoryIssues, statusError: statusIssue,
                observationIssue: observations.isEmpty ? nil : observations.joined(separator: "\n"), activeStateIssue: activeStateIssue))
        }
    }

    package func inventoryObservationRecovered() {
        guard !stopping else { return }
        observationIssue = nil
        updateInventoryIssue()
    }

    package func inventoryObservationFailed(_ error: any Error) {
        guard !stopping else { return }
        NSLog("NeoSimulator automatic device updates: %@", String(describing: error))
        observationIssue = "Live updates are unavailable for physical devices and virtual machines."
        updateInventoryIssue()

    }

    package func processObservationFailed(_ error: any Error) {
        guard !stopping else { return }
        NSLog("NeoSimulator automatic connections: %@", String(describing: error))
        processObservationIssue = "Automatic simulator connections are temporarily unavailable."
        updateInventoryIssue()
    }

    package func processObservationRecovered() {
        guard !stopping, processObservationIssue != nil else { return }
        processObservationIssue = nil
        updateInventoryIssue()
    }

    // Unlike the inventory callbacks, these also apply while quitting. The observation reports only changes, so a
    // value dropped during a quit that is then cancelled would not arrive again.
    package func activeStatesDidChange(_ states: DeviceActiveStates) {
        activeStates = states
        if activeStateIssue != nil {
            activeStateIssue = nil
            updateInventoryIssue()
        }
    }

    /// Earlier values could be stale, so every device becomes unknown.
    package func activeStateObservationFailed(_ error: any Error) {
        NSLog("NeoSimulator active device states: %@", String(describing: error))
        activeStates = DeviceActiveStates()
        activeStateIssue = "Active devices are unavailable. The list does not show which devices are active."
        updateInventoryIssue()
    }

    package func synchronizeConnections() async {
        guard !stopping else { return }
        connectionRetry?.cancel()
        connectionRetry = nil
        synchronizationRequested = true
        guard !synchronizing, !isRefreshingInventory, !isBusy else { return }
        synchronizing = true
        defer { synchronizing = false }
        repeat {
            synchronizationRequested = false
            do {
                if try await controller.synchronizeXcodeConnections() { await refreshSimulators() }
                connectionRetryDelay = .seconds(1)
                connectionRetry?.cancel()
                connectionRetry = nil
            } catch is CancellationError {
            } catch {
                await refreshSimulators()
                reportBackgroundError(error)
                retryConnectionSynchronization(after: error)
            }
        } while synchronizationRequested && !stopping && !isBusy && !isRefreshingInventory
    }

    private func retryConnectionSynchronization(after error: any Error) {
        if let failure = error as? SimulatorHostFailure,
           failure.kind == .preferencesChanged || failure.kind == .unavailableXcode { return }
        guard !stopping, connectionRetry == nil else { return }
        let delay = connectionRetryDelay
        connectionRetryDelay = min(delay * 2, .seconds(30))
        connectionRetry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            self.connectionRetry = nil
            await self.synchronizeConnections()
        }
    }

    private func resumeConnectionSynchronization() {
        guard synchronizationRequested, !synchronizing, !stopping, !isBusy, !isRefreshingInventory else { return }
        Task { await self.synchronizeConnections() }
    }

    package func simulatorInventoryDidChange() async {
        await refreshSimulators()
    }

    package func setLocation(latitude: Double, longitude: Double, for identifier: DeviceInventoryID) {
        setDeviceSetting(.location(latitude: latitude, longitude: longitude), for: identifier)
    }

    /// Shows which device the manager window presents. `device` comes from the current inventory.
    package func inspect(_ device: InventoryDevice?, selectionCount: Int) {
        selection.select(device.flatMap { registry.device(for: $0.id) }, count: selectionCount)
    }

    /// Marks what is known of every device as out of date, when something outside NeoSimulator may have changed it without a signal.
    package func revalidateDevices() {
        guard !stopping else { return }
        registry.revalidate()
    }

    package func setDeviceSetting(_ setting: DeviceSettingChange, for identifier: DeviceInventoryID) {
        guard !stopping, !managingDeviceIDs.contains(identifier), inventory.contains(where: { $0.id == identifier }),
              let device = registry.device(for: identifier) else { return }
        do {
            let write = try device.settings.accept(setting, after: hold(of: identifier, waitsForAttach: setting.waitsForScreenAttach))
            track(write, activity: "Updating device settings…", on: identifier)
        } catch { onError?(error) }
    }

    package func setBackgroundServices(_ targets: [SimulatorBackgroundServiceTarget], enabled: Bool, for identifier: DeviceInventoryID) {
        guard !stopping, !managingDeviceIDs.contains(identifier), let device = inventory.first(where: { $0.id == identifier }),
              let model = registry.device(for: identifier) else { return }
        do {
            try serviceProfiles.record(targets, enabled: enabled, for: identifier,
                productFamily: device.serviceProductFamily, currentConfiguration: model.backgroundServices.configuration)
            let write = try model.backgroundServices.accept(.services(targets, enabled: enabled), after: hold(of: identifier, waitsForAttach: false))
            track(write, activity: "Updating background services…", on: identifier)
        } catch { onError?(error) }
    }

    package func canEditSettings(for identifier: DeviceInventoryID) -> Bool {
        !stopping && !holdsAllEdits && !heldEditDeviceIDs.contains(identifier) && !managingDeviceIDs.contains(identifier)
    }

    package func selectServiceProfile(_ selection: ServiceProfileSelection, for identifier: DeviceInventoryID) {
        guard !stopping, !managingDeviceIDs.contains(identifier),
              let device = inventory.first(where: { $0.id == identifier }), case .simulator = device else { return }
        do {
            try serviceProfiles.assign(selection, to: identifier)
            enqueueServiceConfiguration(for: device)
        } catch { onError?(error) }
    }

    package func revertServiceProfile(for identifier: DeviceInventoryID) {
        guard !stopping, !managingDeviceIDs.contains(identifier),
              let device = inventory.first(where: { $0.id == identifier }) else { return }
        do {
            try serviceProfiles.assign(serviceProfiles.selection(for: identifier), to: identifier)
            enqueueServiceConfiguration(for: device)
        } catch { onError?(error) }
    }

    /// Queues what the device's choice resolves to now. A stopped device takes it at its next boot instead.
    private func enqueueServiceConfiguration(for device: InventoryDevice, automatically: Bool = false) {
        guard device.canInspectBackgroundServices, let configuration = serviceProfiles.configuration(for: device.id),
              let model = registry.device(for: device.id) else { return }
        let epoch = model.epoch
        let completed: (Result<Void, any Error>) -> Void = { [weak self, model] result in
            guard let self else { return }
            switch result {
            case .success:
                if self.registry.device(for: device.id) === model, model.epoch == epoch {
                    self.serviceProfileIssues[device.id] = nil
                }
            case .failure(let error):
                let changeFailure = error as? SimulatorBackgroundServicesUpdateFailure
                let reportedError = changeFailure?.underlyingError ?? error
                // Manual operations and uncertain changes need attention even after this boot or the app ends.
                if !automatically || self.stopping || changeFailure?.outcomeIsUnknown == true {
                    self.onError?(reportedError)
                }
                guard automatically, !self.stopping, !(error is CancellationError) else { return }
                NSLog(
                    "NeoSimulator service profile for %@: %@", device.name,
                    (reportedError as? SimulatorHostFailure)?.technicalDetails ?? String(describing: reportedError))
                // An older boot's application must not leave a warning on a stopped or replacement device.
                guard self.registry.device(for: device.id) === model, model.epoch == epoch,
                    model.canInspectBackgroundServices
                else { return }
                self.serviceProfileIssues[device.id] =
                    "The service profile could not be fully applied to \(device.name). Retry to apply it again."
            }
        }
        do {
            let write = try model.backgroundServices.accept(.configuration(configuration),
                                                            after: hold(of: device.id, waitsForAttach: false))
            track(write, activity: "Applying service profile…", on: device.id, completed: completed)
        } catch { completed(.failure(error)) }
    }

    /// Boots and shared profile changes apply once management finishes. Failed writes report their readback and
    /// wait for another edit, boot, or explicit retry rather than retrying automatically.
    private func applyPendingServiceProfiles() {
        guard !stopping else { return }
        let listed = Set(inventory.map(\.id))
        pendingServiceProfiles = pendingServiceProfiles.filter { listed.contains($0.key) }
        for device in inventory where device.canInspectBackgroundServices && !managingDeviceIDs.contains(device.id) {
            let booted = bootTracker.unappliedBoots.remove(device.id) != nil
            let edited = pendingServiceProfiles.removeValue(forKey: device.id) != nil
            if booted || edited { enqueueServiceConfiguration(for: device, automatically: true) }
        }
    }

    /// Waits for earlier global work and conflicting work on this device.
    /// An attaching screen blocks only operations that restore or disturb its state.
    private func hold(of identifier: DeviceInventoryID, waitsForAttach: Bool) -> Task<Void, Never>? {
        func holds(_ deviceID: DeviceInventoryID?, attaches: Bool) -> Bool {
            deviceID == nil || (deviceID == identifier && (waitsForAttach || !attaches))
        }
        var operations = Set(activeDeviceOperations.filter { holds($0.key, attaches: $0.value.attaches) }.values.map(\.id))
        if let runningOperation { operations.insert(runningOperation.id) }
        for operation in pendingOperations where holds(operation.deviceID, attaches: attachesOnAdmission(operation)) {
            operations.insert(operation.id)
        }
        guard !operations.isEmpty else { return nil }
        return Task {
            for operation in operations where self.unfinishedOperations[operation] != nil {
                await withCheckedContinuation { self.unfinishedOperations[operation]?.append($0) }
            }
        }
    }

    private func finishOperation(_ identifier: UUID) {
        unfinishedOperations.removeValue(forKey: identifier)?.forEach { $0.resume() }
    }

    /// Reports the outcome of an accepted change, which later host work waits for in its device's order.
    private func track(
        _ write: DeviceWrite, activity: String, on identifier: DeviceInventoryID,
        completed: ((Result<Void, any Error>) -> Void)? = nil
    ) {
        acceptedWrites.append(AcceptedWrite(write: write, activity: activity, deviceID: identifier))
        publishQueueState()
        Task {
            var result = await write.task.result
            self.acceptedWrites.removeAll { $0.write.id == write.id }
            self.publishQueueState()
            if self.abandonedWrites.remove(write.id) != nil { result = .failure(QuitOutcome.notRun(activity)) }
            if let completed {
                completed(result)
            } else if case .failure(let error) = result {
                self.onError?((error as? SimulatorBackgroundServicesUpdateFailure)?.underlyingError ?? error)
            }
        }
    }

    package func prepareForQuit() async throws {
        stopping = true
        // Host pairing can wait for trust or a PIN; withdraw that interaction before draining accepted work.
        for request in managementRequests.values where request.isHostPairing {
            request.task?.cancel()
        }
        if connectionRetry != nil { synchronizationRequested = true }
        connectionRetry?.cancel()
        connectionRetry = nil
        let openings = activeDeviceOperations.values.filter { $0.request != nil }.compactMap(\.task)
        cancelPendingOpens()
        registry.stopReading()
        // Accepted changes finish below, but inventory and other state reads can be cancelled.
        // Remember the inventory read before its cancellation can race with resuming the session.
        if registry.isReadingInventory(.coreDevice) { pendingInventorySources.insert(.coreDevice) }
        registry.cancelCoreDeviceInventoryRead()
        controller.stopReads()
        defer { controller.resumeReads() }
        statusRefreshTask?.cancel()
        let preparation = quitPreparation ?? Task { await self.finishAcceptedWork(openings: openings) }
        quitPreparation = preparation
        if let failure = await preparation.value { throw failure }
    }

    /// Waits up to `TerminationTimeout` for accepted work, then rejects queued work and stops
    /// running commands. Transactions and rollbacks finish within the remaining grace period;
    /// unfinished outcomes are reported as unknown. Later commands are bounded too.
    /// Returns any opening failure.
    private func finishAcceptedWork(openings: [Task<Void, any Error>]) async -> (any Error)? {
        let limit = terminationLimit ?? HostPreferences.terminationLimit
        let deadline = ContinuousClock.now + limit
        let postures = Task { await self.stopDevicePostures() }
        var finished = await postures.ends(before: deadline)
        if let operationTask, await !operationTask.ends(before: deadline) { finished = false }
        for accepted in acceptedWrites where await !accepted.write.task.ends(before: deadline) { finished = false }
        // Cancelled trust/PIN interactions retain device ownership until CoreDevice replies, but cannot delay exit.
        for request in managementRequests.values where !request.isHostPairing {
            if let task = request.task, await !task.ends(before: deadline) { finished = false }
        }
        var heldOpenings: Set<Task<Void, any Error>> = []
        for opening in openings where await !opening.ends(before: deadline) {
            heldOpenings.insert(opening)
            finished = false
        }
        uninterruptedCommands.stopForTermination()
        if !finished {
            let unstarted = pendingOperations
            pendingOperations.removeAll()
            for operation in unstarted { finishOperation(operation.id) }
            publishQueueState()
            resumeOperations()
            for operation in unstarted { onError?(QuitOutcome.notRun(operation.activity)) }
            for accepted in acceptedWrites where registry.device(for: accepted.deviceID)?.isUnstarted(accepted.write) == true {
                abandonedWrites.insert(accepted.write.id)
                accepted.write.task.cancel()
            }
            heldOpenings = await waitForStoppedWork(openings: heldOpenings, before: .now + terminationGrace)
        }
        let reads = Task {
            await self.statusRefreshTask?.value
            await self.registry.finishReading()
        }
        if await !reads.ends(before: .now + terminationGrace) {
            NSLog("NeoSimulator: Reads of device state had not stopped when quitting went on.")
        }
        for opening in openings where !heldOpenings.contains(opening) {
            if case .failure(let error) = await opening.result, !(error is CancellationError) { return error }
        }
        return nil
    }

    /// Returns the openings that are still held at `deadline`.
    private func waitForStoppedWork(openings: Set<Task<Void, any Error>>, before deadline: ContinuousClock.Instant) async
        -> Set<Task<Void, any Error>> {
        let activity = runningOperation?.activity ?? activeDeviceOperations.values.first { $0.request == nil }?.activity
        if let operationTask, await !operationTask.ends(before: deadline) { onError?(QuitOutcome.unknown(activity ?? "A change")) }
        for accepted in acceptedWrites where !abandonedWrites.contains(accepted.write.id) {
            if await !accepted.write.task.ends(before: deadline) { onError?(QuitOutcome.unknown(accepted.activity)) }
        }
        for request in managementRequests.values where !request.isHostPairing {
            if let task = request.task, await !task.ends(before: deadline) {
                onError?(QuitOutcome.unknown(request.action.map { "\($0)" } ?? "An inspector change"))
            }
        }
        var held: Set<Task<Void, any Error>> = []
        for opening in openings where await !opening.ends(before: deadline) {
            held.insert(opening)
            onError?(QuitOutcome.unknown("Opening a device"))
        }
        return held
    }

    package func quitRenderer(keepingDevicesRunning: Bool?, beforeEndingSession: () async throws -> Void = {}) async throws {
        do {
            try await prepareForQuit()
            try await controller.quitRenderer(keepingDevicesRunning: keepingDevicesRunning)
            try await beforeEndingSession()
            do { try await controller.endSession() } catch let endingError {
                do { try await controller.beginSession() } catch let recoveryError {
                    throw HostOperationError.temporary(
                        "session-end-recovery",
                        "Could not end the simulator session (\(endingError.localizedDescription)) or resume it (\(recoveryError.localizedDescription))."
                    )
                }
                throw endingError
            }
        } catch { resumeAfterCancelledQuit(); throw error }
    }

    package func resumeAfterCancelledQuit() {
        stopping = false
        quitPreparation = nil
        uninterruptedCommands.resumeAfterCancelledQuit()
        for xcode in pendingDeviceHubExits { deviceHubDidExit(xcodeURL: xcode) }
        registry.resumeReading()
        applyPendingServiceProfiles()
        resumeConnectionSynchronization()
        if pendingInventorySources.contains(.simulators) { Task.immediate { await refreshSimulators() } }
        refreshPendingRemoteInventory()
    }

    private func reportBackgroundError(_ error: any Error) {
        let message = error.localizedDescription
        if backgroundIssue != message {
            NSLog("NeoSimulator: %@", (error as? SimulatorHostFailure)?.technicalDetails ?? String(describing: error))
        }
        backgroundIssue = message
    }

    /// `device` is the one device the operation concerns; without one, it follows and holds the changes of every device.
    private func perform(_ activity: String, device: DeviceInventoryID? = nil, openDevice: SimulatorScreenOpenRequest? = nil,
                         operation: @escaping @MainActor () async throws -> Void) {
        enqueue(PendingOperation(activity: activity, deviceID: device, openDevice: openDevice) { _ in try await operation() })
    }

    /// Orders work per device while allowing different devices to proceed together.
    /// Global operations wait for all prior work and block all later work.
    private func enqueue(_ operation: PendingOperation) {
        guard !stopping else { return }
        var operation = operation
        operation.followsWrites = registry.writeTasks(for: operation.deviceID)
        unfinishedOperations[operation.id] = []
        pendingOperations.append(operation)
        publishQueueState()
        guard operationTask == nil else {
            resumeOperations()
            return
        }
        operationTask = Task {
            defer {
                self.operationTask = nil
                self.publishQueueState()
                self.reconcileDevicePostures()
            }
            while !self.pendingOperations.isEmpty || !self.activeDeviceOperations.isEmpty {
                guard let index = self.nextAdmissibleOperation() else {
                    self.publishQueueState()
                    await withCheckedContinuation { self.operationsChanged = $0 }
                    continue
                }
                let next = self.pendingOperations.remove(at: index)
                // Earlier operations, such as a close that shut the device down, have left the inventory that decides
                // this open. The host rejects an attach to a device that stops later instead of booting it.
                let attaches = self.attachesOnAdmission(next)
                if let device = next.deviceID {
                    let task = Task {
                        for write in next.followsWrites { _ = await write.result }
                        try await next.run(attaches)
                        try Task.checkCancellation()
                    }
                    self.activeDeviceOperations[device] = ActiveDeviceOperation(id: next.id, request: next.openDevice, task: task,
                                                                                activity: next.activity, attaches: attaches)
                    self.publishQueueState()
                    Task { await self.finishDeviceOperation(on: device, task) }
                } else {
                    self.runningOperation = next
                    self.publishQueueState()
                    defer { self.runningOperation = nil }
                    var failure: (any Error)?
                    for write in next.followsWrites { _ = await write.result }
                    do { try await next.run(false) }
                    catch { failure = error }
                    if !self.stopping { await self.refreshCatalog() }
                    self.finishOperation(next.id)
                    if let failure { self.onError?(failure) }
                }
            }
        }
    }

    private func finishDeviceOperation(on device: DeviceInventoryID, _ task: Task<Void, any Error>) async {
        let opens = activeDeviceOperations[device]?.request != nil
        defer {
            if let operation = activeDeviceOperations.removeValue(forKey: device) { finishOperation(operation.id) }
            publishQueueState()
            resumeOperations()
        }
        var failure: (any Error)?
        var refreshesCatalog = true
        do { try await task.value }
        catch {
            refreshesCatalog = !opens
            if !opens || !(error is CancellationError) { failure = error }
        }
        // Presentation and owned cleanup have finished, so the refresh below is not part of the cancellable open.
        activeDeviceOperations[device]?.task = nil
        if opens { openingDeviceIDs.remove(device) }
        if !stopping, refreshesCatalog || !pendingInventorySources.isEmpty { await refreshCatalog() }
        // A quit throws an opening's failure from its task.
        if let failure, !opens || !stopping { onError?(failure) }
    }

    private func publishQueueState() {
        isBusy = !activeDeviceOperations.isEmpty || runningOperation != nil || !pendingOperations.isEmpty
        resumeConnectionSynchronization()
        holdsAllEdits = runningOperation != nil || pendingOperations.contains { $0.deviceID == nil }
        heldEditDeviceIDs = Set(pendingOperations.filter { !attachesOnAdmission($0) }.compactMap(\.deviceID))
            .union(activeDeviceOperations.filter { !$0.value.attaches }.keys)
        queuedDeviceIDs = Set(activeDeviceOperations.keys).union(pendingOperations.compactMap(\.deviceID))
        activity = runningOperation?.activity ?? activeDeviceOperations.values.first?.activity ?? pendingOperations.first?.activity
            ?? acceptedWrites.first?.activity ?? ""
    }

    /// The earliest pending operation that nothing running or accepted before it holds.
    private func nextAdmissibleOperation() -> Int? {
        let held = Set(activeDeviceOperations.keys)
        for (index, operation) in pendingOperations.enumerated() {
            guard let device = operation.deviceID else { return held.isEmpty ? index : nil }
            if !held.contains(device) { return index }
        }
        return nil
    }

    /// Whether admitting `operation` now would only attach the screen of its running device.
    private func attachesOnAdmission(_ operation: PendingOperation) -> Bool {
        guard operation.attachesRunningDevice, let request = operation.openDevice else { return false }
        return devices.contains { $0.inventoryID == request.deviceID && $0.state == "Booted" }
    }

    private func resumeOperations() {
        operationsChanged?.resume()
        operationsChanged = nil
    }

}

/// Finds the simulator boots that successive inventories show, whether or not NeoSimulator started them.
private struct SimulatorBootTracker {
    private struct Observed {
        package var isRunning: Bool
        /// Last reported date, retained while waiting for the new boot's date.
        package var bootDate: Date?
        package var bootAwaitingDateObservedAt: Date?
    }

    private var observed: [DeviceInventoryID: Observed] = [:]
    /// Capture before inventory I/O so boots during the first read still belong to this observation.
    private let observationStartedAt = Date()
    /// Boots that no profile has been queued for. A device that stopped again keeps its entry until it next boots, which
    /// asks for the same one application.
    package var unappliedBoots: Set<DeviceInventoryID> = []

    /// A device that an incomplete inventory retains keeps its last values here, so it shows no boot.
    package mutating func observe(_ inventory: [InventoryDevice]) {
        var current: [DeviceInventoryID: Observed] = [:]
        for item in inventory {
            guard case .simulator(let device) = item else { continue }
            let isRunning = item.canInspectBackgroundServices
            let date = device.lastBootDate
            guard let previous = observed[item.id] else {
                // An unknown running device can be an old device from a recovered source. Wait for a boot date or a
                // stopped state; a restart that NeoSimulator ran already supplies its own evidence.
                if isRunning, date == nil, !unappliedBoots.contains(item.id) { continue }
                if isRunning, let date, date >= observationStartedAt { unappliedBoots.insert(item.id) }
                current[item.id] = Observed(isRunning: isRunning, bootDate: date)
                continue
            }
            let started = isRunning && !previous.isRunning
            var next = Observed(isRunning: isRunning, bootDate: date ?? previous.bootDate,
                                bootAwaitingDateObservedAt: previous.bootAwaitingDateObservedAt)
            if !isRunning { next.bootAwaitingDateObservedAt = nil }
            else if started {
                unappliedBoots.insert(item.id)
                next.bootAwaitingDateObservedAt = date == nil || date == previous.bootDate ? .now : nil
            } else if let observedAt = previous.bootAwaitingDateObservedAt {
                // A delayed date cannot be newer than the boot observation it identifies.
                if let date, date != previous.bootDate {
                    if date > observedAt { unappliedBoots.insert(item.id) }
                    next.bootAwaitingDateObservedAt = nil
                }
            } else if let date, let known = previous.bootDate, date != known {
                unappliedBoots.insert(item.id)
            }
            current[item.id] = next
        }
        observed = current
        unappliedBoots.formIntersection(current.keys)
    }

    /// Counts a restart or erase that NeoSimulator ran, which an inventory may show no difference for.
    /// An inventory may already have recorded that boot while management held its application.
    package mutating func noteBoot(of identifier: DeviceInventoryID) {
        guard identifier.isSimulator, unappliedBoots.insert(identifier).inserted else { return }
        observed[identifier, default: Observed(isRunning: true, bootDate: nil)].bootAwaitingDateObservedAt = .now
    }
}

private extension DeviceSettingChange {
    /// A connecting screen restores the device's saved audio routes and location, and Display Zoom changes the
    /// framebuffer and relaunches the guest's interface, so these writes wait for a screen that is attaching.
    var waitsForScreenAttach: Bool {
        switch self {
        case .displayZoom, .audioInputDevice, .audioOutputDevice, .location, .locationScenario, .clearLocation: true
        case .appearance, .contentSize, .boldText, .increaseContrast, .lookAndFeel, .liquidGlassOpacity, .colorFilter,
             .reduceMotion, .showBorders, .reduceTransparency, .voiceOver, .volume: false
        }
    }
}

private struct InventoryReadError: LocalizedError {
    package let issues: [DeviceInventoryIssue]
    package let statusError: (any Error)?
    package let observationIssue: String?
    package let activeStateIssue: String?

    package var errorDescription: String? {
        let messages = issues.map { issue in
            let source: String
            switch issue.source {
            case .coreDevice: return "Physical devices and virtual machines could not be read."
            case .rendererOwnership: source = "Open Screens"
            case .simulatorBootDates(let xcode, _): source = "\(xcode.deletingPathExtension().lastPathComponent) boot times"
            case .simulators(let xcode, _): source = xcode?.deletingPathExtension().lastPathComponent ?? "Simulators"
            }
            return "\(source): \(issue.error.localizedDescription)"
        }
        return (messages + [statusError?.localizedDescription, observationIssue, activeStateIssue].compactMap { $0 })
            .joined(separator: "\n")
    }
}

/// What became of work accepted before a quit that did not finish in the time the quit had.
private enum QuitOutcome: LocalizedError {
    case notRun(String)
    case unknown(String)

    package var errorDescription: String? {
        switch self {
        case .notRun(let activity): "\(activity) did not run, because NeoSimulator quit first."
        case .unknown(let activity): "\(activity) had not finished when NeoSimulator quit, so what it changed is unknown."
        }
    }
}

private struct DeviceManagementFailure: LocalizedError {
    package let devices: [InventoryDevice]
    package let report: DeviceManagementReport
    package var presentationError: (any Error)? = nil

    package var errorDescription: String? { "Some device operations could not be completed." }

    package var recoverySuggestion: String? {
        let failures = report.results.compactMap { result -> String? in
            guard let error = result.error else { return nil }
            let name = devices.first { $0.id == result.deviceID }?.name ?? "Device"
            let completed = result.completedSteps.isEmpty ? "" : "\nCompleted: \(result.completedSteps.joined(separator: ", "))."
            let reason: String
            if error is CancellationError {
                reason = result.completedSteps.isEmpty
                    ? "The operation was stopped before the requested change was applied."
                    : "The operation was stopped."
            } else {
                reason = error.localizedDescription
            }
            return "\(name): \(reason)\(completed)"
        }
        return (failures + [presentationError?.localizedDescription].compactMap { $0 }).joined(separator: "\n\n")
    }
}

package struct InspectorOperationFailure: LocalizedError {
    package let deviceName: String
    package let error: any Error
    package init(deviceName: String, error: any Error) {
        self.deviceName = deviceName
        self.error = error
    }
    package var errorDescription: String? { "\(deviceName): \(error.localizedDescription)" }
    package var recoverySuggestion: String? {
        guard let failure = error as? DeviceInspectorFailure else { return nil }
        switch failure.partialCompletion {
        case .applicationDataDownload(let destination):
            return "The incomplete export is retained at \(destination.path)."
        case .applicationDataReplacement(_, let stopped, let modified):
            return [stopped ? "The application may have been stopped." : nil,
                    modified ? "Its data may have been partially replaced. Inspect the application before retrying." : nil]
                .compactMap { $0 }.joined(separator: " ")
        case .reportDownload(let destination, let remaining, let updated):
            return "\(updated ? "The report was saved to \(destination.path). " : "")The remaining transfer data is at \(remaining.path)."
        case nil: return nil
        }
    }
}
