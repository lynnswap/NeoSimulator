import Foundation
import NeoSimulatorDeviceIO
import Observation

/// Retains one ``DeviceModel`` per listed device for the application's lifetime.
///
/// Registries are process-local. Other processes' changes arrive through observed signals
/// or revalidation, such as on foreground activation.
///
/// A device leaves ``devices`` only when every source that listed it answers without it, so a source that cannot be read
/// does not remove what it listed.
@MainActor @Observable
public final class DeviceRegistry {
    /// The listed devices, in inventory order. This is empty until the first ``refresh()`` publishes.
    public private(set) var devices: [DeviceModel] = []
    /// The inventory sources that the last read could not read. What only they list stays in `devices`.
    package private(set) var inventoryIssues: [DeviceInventoryIssue] = []

    @ObservationIgnored package let source: any DeviceStateSource
    /// The categories whose services each device's ``DeviceModel/backgroundServices`` reads and changes. Devices read
    /// their services again when this changes, because what they read covers the earlier categories.
    @ObservationIgnored package var backgroundServiceCatalog = BackgroundServiceCatalog.builtIn {
        didSet {
            guard backgroundServiceCatalog != oldValue else { return }
            for model in models.values { model.backgroundServices.catalogDidChange() }
        }
    }
    @ObservationIgnored private var models: [DeviceInventoryID: DeviceModel] = [:]
    @ObservationIgnored private var readsStopped = false
    private struct InventoryRead {
        let task: Task<Void, any Error>
        var snapshot: DeviceInventorySnapshot?
    }
    @ObservationIgnored private var reads: [DeviceInventorySource: (running: InventoryRead, queued: InventoryRead?)] = [:]
    @ObservationIgnored private var simulatorMetadata: [String: CoreDeviceInventoryRecord]?
    /// The devices that a screen connected to after the running simulator read began.
    @ObservationIgnored private var connectedDuringRead: Set<DeviceInventoryID> = []

    /// Reads real devices through CoreSimulator, CoreDevice, and their command-line tools. Nothing is read until ``refresh()``.
    public convenience init() { self.init(source: LiveDeviceStateSource()) }

    package init(source: any DeviceStateSource) { self.source = source }

    /// Returns the model of a listed device, or of a device that an open session is showing.
    ///
    /// - Parameter id: The device's identity.
    /// - Returns: The device's model, or `nil` if the registry has none.
    public func device(for id: DeviceInventoryID) -> DeviceModel? { models[id] }

    /// Reads the inventory, and returns once a read that began after this call has been published. Callers during a read
    /// share the one read that follows it.
    ///
    /// A source that cannot be read does not fail this call, and the devices it last listed stay in ``devices``.
    /// Cancelling the caller does not stop the read: this method waits for it, publishes its result, and then throws.
    ///
    /// - Throws: `CancellationError` if the caller is cancelled.
    public func refresh() async throws {
        async let coreDevices: Void = refresh(.coreDevice)
        try await refresh(.simulators)
        try await coreDevices
    }

    package func refresh(_ kind: DeviceInventorySource, snapshot: DeviceInventorySnapshot? = nil) async throws {
        let task: Task<Void, any Error>
        if let queued = reads[kind]?.queued {
            // A read requested after an operation must fetch current inventory. A queued observation may predate it.
            if snapshot == nil { reads[kind]?.queued?.snapshot = nil }
            task = queued.task
        } else { task = beginInventoryRead(kind, snapshot: snapshot) }
        try await task.value
        try Task.checkCancellation()
    }

    package func isReadingInventory(_ source: DeviceInventorySource) -> Bool { reads[source] != nil }

    package func cancelCoreDeviceInventoryRead() {
        reads[.coreDevice]?.running.task.cancel()
        reads[.coreDevice]?.queued?.task.cancel()
    }

    private func beginInventoryRead(_ kind: DeviceInventorySource, snapshot observed: DeviceInventorySnapshot?) -> Task<Void, any Error> {
        let previous = reads[kind]?.running.task
        let task = Task { [weak self, source] in
            _ = await previous?.result
            defer { self?.inventoryReadEnded(kind) }
            try Task.checkCancellation()
            if kind == .simulators { self?.connectedDuringRead = [] }
            let requested = if let self { self.reads[kind]?.running.snapshot } else { observed }
            let snapshot = if let requested { requested } else { try await source.inventory(kind) }
            try Task.checkCancellation()
            self?.apply(snapshot, from: kind)
        }
        let read = InventoryRead(task: task, snapshot: observed)
        if previous != nil { reads[kind]?.queued = read }
        else { reads[kind] = (read, nil) }
        return task
    }

    private func inventoryReadEnded(_ kind: DeviceInventorySource) {
        reads[kind] = reads[kind]?.queued.map { ($0, nil) }
    }

    private func apply(_ snapshot: DeviceInventorySnapshot, from kind: DeviceInventorySource) {
        // Preserve the other source's current models, including changes from connected screens.
        let unchanged = devices.filter { !kind.includes($0.inventory) }
        let other = DeviceInventorySnapshot(devices: unchanged.map(\.inventory),
            issues: inventoryIssues.filter { !kind.includes($0) },
            sources: Dictionary(uniqueKeysWithValues: unchanged.map { ($0.id, $0.sources) }),
            simulatorMetadata: simulatorMetadata)
        switch kind {
        case .simulators:
            apply(snapshot.addingCoreDevices(other))
        case .coreDevice:
            if let metadata = snapshot.simulatorMetadata { simulatorMetadata = metadata }
            apply(other.addingCoreDevices(snapshot))
        }
    }

    /// Marks every device's state out of date. Only what something holds through ``DeviceModel/keepCurrent(_:)`` reads now.
    public func revalidate() {
        for model in models.values { model.revalidate() }
    }

    /// Updates inventory while retaining existing models.
    /// Remove a device only when every source that listed it successfully reports its absence.
    /// Retired work cannot publish to a replacement model. A screen's newer boot state takes
    /// precedence over a read started before that connection.
    package func apply(_ snapshot: DeviceInventorySnapshot) {
        var listed: [DeviceModel] = []
        var seen: Set<DeviceInventoryID> = []
        for device in snapshot.devices where seen.insert(device.id).inserted {
            let model = models[device.id]
            let current = Self.retainingUnreadValues(of: model?.inventory, in: device, snapshot: snapshot,
                                                     keepingState: connectedDuringRead.contains(device.id))
            let unreadSources = model?.sources.filter { snapshot.retains([$0]) } ?? []
            let sources = snapshot.sources(of: device).union(unreadSources)
            if let model {
                model.update(current, sources: sources)
                listed.append(model)
            } else {
                let model = makeModel(current)
                model.update(current, sources: sources)
                listed.append(model)
            }
        }
        for model in devices where !seen.contains(model.id) {
            if snapshot.retains(model.sources) { listed.append(model) }
            else {
                model.retire()
                models[model.id] = nil
            }
        }
        if listed.map(\.id) != devices.map(\.id) { devices = listed }
        inventoryIssues = snapshot.issues
    }

    /// CoreDevice and renderer ownership add to a simulator's record, so failing to read them says nothing of it.
    private static func retainingUnreadValues(of previous: InventoryDevice?, in device: InventoryDevice, snapshot: DeviceInventorySnapshot,
                                              keepingState: Bool) -> InventoryDevice {
        guard case .simulator(let new) = device, case .simulator(let old)? = previous else { return device }
        var owner = new.ownerXcodeURL
        var coreDevice = new.coreDevice
        if !snapshot.didRead(.rendererOwnership) { owner = old.ownerXcodeURL }
        if !snapshot.didRead(.coreDevice), new.coreDevice == nil, let record = old.coreDevice {
            coreDevice = record
        }
        return .simulator(new.inventoryCopy(ownerXcodeURL: owner, state: keepingState ? old.state : nil,
                                            lastBootDate: keepingState ? old.lastBootDate : new.lastBootDate ?? old.lastBootDate)
            .withCoreDevice(coreDevice))
    }

    private func makeModel(_ device: InventoryDevice, channel: SimulatorDeviceChannel? = nil) -> DeviceModel {
        let model = DeviceModel(inventory: device, source: source, registry: self, readsStopped: readsStopped)
        if let channel { model.follow(channel) }
        else if case .simulator(let identifier, let path) = device.id.destination {
            model.follow(DeviceIOHub.shared.channel(for: .device(DeviceAddress(identifier: identifier, deviceSetPath: path))))
        }
        models[device.id] = model
        return model
    }

    /// The model of a device that a session is about to show, which a process with no inventory has only from here. `device`
    /// and `lastBootDate` are the record that the session connected from, which can be newer than the last inventory read.
    package func presentedModel(of device: AvailableDevice, lastBootDate: Date?, ownerXcodeURL: URL?, channel: SimulatorDeviceChannel) -> DeviceModel {
        let id = DeviceInventoryID.simulator(udid: device.identifier, deviceSetPath: device.deviceSetPath)
        let model = models[id] ?? makeModel(.simulator(SimulatorHostDevice(presenting: device, ownerXcodeURL: ownerXcodeURL)), channel: channel)
        model.follow(channel)
        model.observeConnection(to: device, lastBootDate: lastBootDate)
        if reads[.simulators] != nil { connectedDuringRead.insert(id) }
        return model
    }

    package func presentationEnded(of model: DeviceModel) {
        guard !model.isPresented, !devices.contains(where: { $0 === model }), models[model.id] === model else { return }
        models[model.id] = nil
    }

    /// Stops the state reads running now and refuses new ones until ``resumeReading()``, without stopping any change.
    package func stopReading() {
        readsStopped = true
        for model in models.values { model.stopReading() }
    }

    package func resumeReading() {
        readsStopped = false
        for model in models.values { model.resumeReading() }
    }

    package func finishReading() async {
        if let coreDeviceRead = reads[.coreDevice] { _ = await (coreDeviceRead.queued ?? coreDeviceRead.running).task.result }
        for model in Array(models.values) { await model.finishReading() }
    }

    /// The accepted changes of one device, or of every device, that have not finished.
    package func writeTasks(for id: DeviceInventoryID?) -> [Task<Void, any Error>] {
        guard let id else { return models.values.flatMap(\.writeTasks) }
        return models[id]?.writeTasks ?? []
    }
}
