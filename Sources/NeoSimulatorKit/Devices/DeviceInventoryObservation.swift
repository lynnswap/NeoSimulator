import Foundation
import NeoSimulatorDeviceIO

/// Publishes the CoreDevice inventory as the service reports changes.
@MainActor
package final class DeviceInventoryObservation {
    /// Fires after the change stream is subscribed, before its initial inventory snapshot.
    package var onReady: (() -> Void)?
    package var onChange: ((DeviceInventorySnapshot) async -> Void)?
    package var onError: ((any Error) -> Void)?

    private let source: any DeviceInventoryChangeSource
    private var startTask: Task<Void, any Error>?
    private var observationTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var stopping = false

    package init(source: any DeviceInventoryChangeSource = CoreDeviceInventoryChangeSource()) { self.source = source }

    deinit {
        startTask?.cancel()
        observationTask?.cancel()
    }

    /// Initializes the device service and starts observing its connected-device changes.
    package func start() async throws {
        guard !stopping else { throw CancellationError() }
        if let startTask { try await startTask.value; return }
        guard observationTask == nil else { return }
        let task = Task { [self] in
            try await self.initializeSource()
            try Task.checkCancellation()
            guard !self.stopping else { throw CancellationError() }
            let (ready, readiness) = AsyncThrowingStream<Void, any Error>.makeStream()
            self.observationTask = Task { [weak self, source = self.source] in
                var subscribed = false
                defer {
                    self?.observationTask = nil
                    readiness.finish()
                }
                do {
                    try await Self.follow(source, onReady: { [weak self] in
                        guard let self, !self.stopping, !Task.isCancelled else { return }
                        subscribed = true
                        self.onReady?()
                        readiness.yield(())
                        readiness.finish()
                    }, publish: { [weak self] snapshot in
                        guard let self, !self.stopping, !Task.isCancelled else { return }
                        await self.onChange?(snapshot)
                    })
                } catch let failure as RecordReadFailure {
                    guard let self, !self.stopping, !Task.isCancelled else { return }
                    await self.onChange?(LiveDeviceInventory.failedCoreDeviceInventory(failure.error))
                } catch {
                    guard let self, !self.stopping, !Task.isCancelled else { return }
                    if subscribed { self.onError?(error) }
                    else { readiness.finish(throwing: error) }
                }
            }
            for try await _ in ready { break }
            try Task.checkCancellation()
        }
        startTask = task
        defer { startTask = nil }
        try await task.value
    }

    private enum Event {
        case membership([String: CoreDeviceInventoryMember])
        case device(String, UUID, failure: (any Error)?)
    }

    private struct Subscription {
        let member: CoreDeviceInventoryMember
        let generation: UUID
        let task: Task<Void, Never>
        var record: CoreDeviceDevice
    }

    private struct RecordReadFailure: Error {
        let error: any Error
    }

    private static func read(_ member: CoreDeviceInventoryMember) throws -> CoreDeviceDevice {
        do { return CoreDeviceDevice(try member.read()) }
        catch is CancellationError { throw CancellationError() }
        catch { throw RecordReadFailure(error: error) }
    }

    private static var ended: DeviceIOError {
        .unavailable("device-inventory-observation", "Connected-device observation ended.")
    }

    /// Publishes in stream order, waiting for a retired subscription before releasing its native device.
    private static func follow(_ source: any DeviceInventoryChangeSource, onReady: @escaping @MainActor () -> Void,
                               publish: @MainActor (DeviceInventorySnapshot) async -> Void) async throws {
        let (events, send) = AsyncThrowingStream<Event, any Error>.makeStream()
        let membership = Task {
            do {
                try await source.follow(onReady: onReady, onMembership: { send.yield(.membership($0)) })
                send.finish(throwing: ended)
            } catch { send.finish(throwing: error) }
        }
        var subscriptions: [String: Subscription] = [:]
        let result: Result<Void, any Error>
        do {
            for try await event in events {
                try Task.checkCancellation()
                switch event {
                case .membership(let members):
                    let retired = subscriptions.filter { members[$0.key]?.identity != $0.value.member.identity }
                    for (identifier, subscription) in retired {
                        subscriptions.removeValue(forKey: identifier)
                        subscription.task.cancel()
                    }
                    for subscription in retired.values { await subscription.task.value }
                    for (identifier, member) in members where subscriptions[identifier] == nil {
                        try Task.checkCancellation()
                        let record = try read(member)
                        let generation = UUID()
                        let task = Task {
                            let failure: any Error
                            do {
                                try await member.follow {
                                    if !Task.isCancelled { send.yield(.device(identifier, generation, failure: nil)) }
                                }
                                failure = ended
                            } catch { failure = error }
                            if !Task.isCancelled { send.yield(.device(identifier, generation, failure: failure)) }
                        }
                        subscriptions[identifier] = Subscription(member: member, generation: generation, task: task, record: record)
                    }
                case .device(let identifier, let generation, let failure):
                    // A queued event can belong to a device instance that has already been replaced.
                    guard let subscription = subscriptions[identifier], subscription.generation == generation else { continue }
                    if let failure { throw failure }
                    let record = try read(subscription.member)
                    guard record != subscription.record else { continue }
                    subscriptions[identifier]?.record = record
                }
                let records = subscriptions.sorted { $0.key < $1.key }.map { $0.value.record }
                await publish(LiveDeviceInventory.coreDeviceInventory(records))
            }
            try Task.checkCancellation()
            result = .success(())
        } catch { result = .failure(error) }

        send.finish()
        membership.cancel()
        for subscription in subscriptions.values { subscription.task.cancel() }
        await membership.value
        for subscription in subscriptions.values { await subscription.task.value }
        try result.get()
    }

    /// Reports an initialization timeout and rejoins the shared task so observation can start
    /// when it finishes.
    private func initializeSource() async throws {
        while true {
            do {
                try await source.initialize()
                return
            } catch let failure as DeviceOperationFailure {
                guard case .noAnswer = failure, !stopping else { throw failure }
                onError?(failure)
            }
        }
    }

    /// Cancels observation and waits until no further callbacks can be delivered.
    package func stop() async {
        if let stopTask { await stopTask.value; return }
        stopping = true
        let starting = startTask
        let observing = observationTask
        starting?.cancel()
        observing?.cancel()
        let task = Task {
            _ = await starting?.result
            await observing?.value
        }
        stopTask = task
        await task.value
        startTask = nil
        observationTask = nil
    }
}
