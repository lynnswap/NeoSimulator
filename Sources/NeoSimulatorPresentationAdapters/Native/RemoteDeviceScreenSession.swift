import AppKit
import NeoSimulatorDeviceIO
import NeoSimulatorKit
import OSLog

package struct RemoteDeviceVideoAttributes: Equatable, Sendable {
    package let aspectRatio: CGSize
    package let contentsRect: CGRect
    package let scaleFactor: Float
    package let orientation: RemoteDeviceOrientation?
}

/// Owns one CoreDevice screen connection and its input resources on the main actor.
@MainActor
package final class RemoteDeviceScreenSession {
    package enum State: Equatable, Sendable { case idle, connecting, connected, stopping, stopped, failed }

    package let device: CoreDeviceInventoryRecord
    package var deviceID: DeviceInventoryID { .coreDevice(device.identifier) }
    /// The device's frame, with its screen inside it.
    package var contentView: NSView { frame }
    /// Root of the native input hierarchy; its focused responder handles AppKit events.
    /// Media streams use the explicit HID methods below.
    package var nativeInputView: NSView? { transport?.nativeInputView }
    /// DeviceKit's rotation and posture controls for the device view that the transport shows.
    package var nativePoseControls: NativeDevicePoseControls? { transport?.nativePoseControls }
    package var visibleDisplays: [AnyHashable] { transport?.visibleDisplays ?? [] }
    package var canCaptureScreenshot: Bool { state == .connected && !isChangingDisplay && transport?.canCaptureScreenshot == true }
    package var canRecordScreen: Bool { state == .connected && !isChangingDisplay && transport?.canRecordScreen == true }
    package var recordingState: RemoteDeviceRecordingState { recording.state }
    /// The start time while a native recording is active.
    package var recordingStartDate: Date? { recording.startDate }
    /// True while starting, stopping, or retaining a handle after a failed stop.
    package var hasUnfinishedRecording: Bool { recording.hasUnfinishedRecording }
    /// Retained until explicitly discarded, including after a save failure or screen shutdown.
    package var completedRecording: RemoteDeviceRecording? { recording.completed }
    package var recordingError: (any Error)? { recording.lastError }
    package private(set) var state = State.idle
    package private(set) var lastError: (any Error)?
    package private(set) var videoAttributes: RemoteDeviceVideoAttributes?
    package private(set) var hasReceivedFrame = false
    package var inputCapabilities: Set<RemoteDeviceInputKind> {
        state == .connected && !isChangingDisplay ? transport?.inputCapabilities ?? [] : []
    }
    package var onStateChange: (() -> Void)?
    /// Drains input already accepted by the presentation's existing queue.
    package var prepareForDisplayChange: (() async -> Void)?
    /// Called when native HID services disappear. Geometry readiness changes do not invoke this callback.
    package var onInputCapabilitiesLost: ((Set<RemoteDeviceInputKind>) -> Void)?
    /// Receives presses of the device frame's buttons, with the HID usages to send for them.
    package var onFrameButton: ((_ usagePage: Int, _ usage: Int, RemoteDeviceButtonState) -> Void)?
    /// Receives failures reading a pressed frame button.
    package var onFrameButtonFailure: ((any Error) -> Void)?
    /// Receives each app-resize failure that leaves the screen connected; lastError also keeps it.
    package var onAppResizeFailure: ((any Error) -> Void)?

    private let makeTransport: @MainActor (CoreDeviceInventoryRecord, NSView, String?) async throws -> any RemoteScreenTransport
    private let captureSources: any RemoteScreenCaptureSourceCatalog
    private let makeResizeTransport: @MainActor (CoreDeviceInventoryRecord) async throws -> (any AppResizeTransport)?
    private let readDisplay: @MainActor (CoreDeviceInventoryRecord) async throws -> RemoteDeviceDisplay?
    private let frame = RemoteDeviceFrameView()
    private var framePreparation: Task<Void, Never>?
    /// The display that the transport last reported showing. The frame follows it without another read.
    private var shownDisplay: RemoteDeviceDisplay?
    /// The reported display whose frame could not be made, which is not tried again while no other display's
    /// frame is shown.
    private var unframedDisplay: RemoteDeviceDisplay?
    /// The shown display's quarter-turn orientation, as the transport last reported it.
    private var displayAngle: CGFloat?
    /// Whether the frame's chrome still surrounds another display than the reported one, whose frame is being made.
    private var frameAwaitsShownDisplay: Bool {
        guard let shownDisplay, frame.chrome != nil else { return false }
        return shownDisplay != frame.display && shownDisplay != unframedDisplay
    }
    private var transport: (any RemoteScreenTransport)? {
        didSet { frame.framesScreen = transport?.drawsDevice != true }
    }
    private var starting: Task<Void, any Error>?
    private var stopping: Task<Void, any Error>?
    private var generation = 0
    private let recording = RemoteScreenRecording()
    private var resizeTransport: (any AppResizeTransport)?
    private var resizeSession: (any AppResizeSession)?
    private var resizeEligibility = AppResizeEligibility.unavailable
    private var resizeEligibilityTask: Task<Void, Never>?
    private var resizeUpdates: Task<Void, Never>?
    private var resizeInvalidation: Task<Void, Never>?
    private struct ResizeOperation {
        enum Intent { case startResize, restorePrimary }
        let intent: Intent
        let task: Task<Void, any Error>
    }
    private var resizeOperation: ResizeOperation?
    private var resizeAdjustment: Task<Void, Never>?
    private var pendingAppSize: CGSize?
    private var frameWaiter: CheckedContinuation<Void, any Error>?
    private var frameWaitIdentifier: UUID?
    private var capturesInFlight = 0
    private var captureWaiters: [CheckedContinuation<Void, Never>] = []
    package var isChangingDisplay: Bool { resizeOperation != nil }
    package var supportsAppResize: Bool { resizeTransport != nil || resizeSession != nil }
    package var isResizingApp: Bool { resizeSession != nil }
    package var resizedDisplayUniqueID: String? { resizeSession?.displayUniqueID }
    package private(set) var appResizeGeometry: AppResizeGeometry?
    package var canResizeApp: Bool {
        !isChangingDisplay && !hasUnfinishedRecording
            && (resizeSession != nil || state == .connected && resizeEligibility == .eligible)
    }
    /// The Mac screen-capture source chosen for this device, used by the next connection.
    package var captureSource: RemoteScreenCaptureSource? { captureSources.chosenSource(for: device.identifier) }
    /// True when connecting failed because no connected capture source is chosen for this device.
    package var needsCaptureSource: Bool { lastError is RemoteScreenCaptureSourceError }

    /// Opens another presentation of the same guest through the same transport factory.
    package func makeAdditionalSession() -> RemoteDeviceScreenSession {
        RemoteDeviceScreenSession(
            device: device, captureSources: captureSources, makeResizeTransport: makeResizeTransport,
            readDisplay: readDisplay, makeTransport: makeTransport)
    }

    package convenience init(device: CoreDeviceInventoryRecord) {
        let sources = ScreenCaptureSourceCatalog.shared
        self.init(device: device, captureSources: sources, makeResizeTransport: CoreDeviceScreenTransport.resizeTransport,
                  readDisplay: CoreDeviceScreenTransport.primaryDisplay) {
            try await CoreDeviceScreenTransport.make($0, contentView: $1, displayUniqueID: $2, captureSources: sources)
        }
    }

    package init(device: CoreDeviceInventoryRecord,
         captureSources: any RemoteScreenCaptureSourceCatalog = ScreenCaptureSourceCatalog.shared,
         makeResizeTransport: @escaping @MainActor (CoreDeviceInventoryRecord) async throws -> (any AppResizeTransport)? = { _ in nil },
         readDisplay: @escaping @MainActor (CoreDeviceInventoryRecord) async throws -> RemoteDeviceDisplay? = { _ in nil },
         makeTransport: @escaping @MainActor (CoreDeviceInventoryRecord, NSView, String?) async throws -> any RemoteScreenTransport) {
        self.device = device
        self.captureSources = captureSources
        self.makeTransport = makeTransport
        self.makeResizeTransport = makeResizeTransport
        self.readDisplay = readDisplay
        recording.onChange = { [weak self] in self?.onStateChange?() }
    }

    isolated deinit {
        framePreparation?.cancel()
        starting?.cancel()
        resizeOperation?.task.cancel()
        resizeAdjustment?.cancel()
        resizeEligibilityTask?.cancel()
        resizeUpdates?.cancel()
        resizeInvalidation?.cancel()
        let resizeSession = resizeSession
        let transport = transport
        let recording = recording
        Task { @MainActor in
            do {
                _ = try await recording.stop()
                try await transport?.stop()
                try resizeSession?.invalidate()
            }
            catch { NSLog("NeoSimulator remote screen cleanup failed: %@", String(describing: error)) }
        }
    }

    package func start() async throws {
        if let stopping { try await stopping.value }
        if let starting { try await starting.value; return }
        if state == .connected { return }
        if transport != nil || resizeSession != nil { try await stop() }
        prepareFrame()
        generation += 1
        let token = generation
        lastError = nil
        hasReceivedFrame = false
        state = .connecting
        let task = Task { [self] in
            defer { starting = nil }
            do {
                let transport = try await makeTransport(device, frame.screen, nil)
                self.transport = transport
                do {
                    try Task.checkCancellation()
                    guard generation == token else { throw CancellationError() }
                    onStateChange?()
                    try await transport.start { [weak self] event in
                        guard let self, self.generation == token else { return }
                        self.receive(event)
                    }
                    try Task.checkCancellation()
                    guard generation == token else { throw CancellationError() }
                    do {
                        resizeTransport = try await makeResizeTransport(device)
                        try Task.checkCancellation()
                        guard generation == token else { throw CancellationError() }
                        if let resizeTransport { try await observeResizability(resizeTransport) }
                    } catch {
                        try Task.checkCancellation()
                        if error is CancellationError { throw error }
                        resizeTransport = nil
                        resizeEligibility = .unavailable
                        reportResizeFailure(error)
                    }
                    try Task.checkCancellation()
                    guard generation == token else { throw CancellationError() }
                    onStateChange?()
                } catch {
                    if stopping != nil || recording.hasUnfinishedRecording { throw error }
                    do {
                        try await transport.stop()
                        if self.transport === transport { self.transport = nil }
                    }
                    catch let cleanup { throw Self.combining(error, cleanup: cleanup) }
                    throw error
                }
            } catch {
                if generation == token, !recording.hasUnfinishedRecording {
                    state = error is CancellationError ? .stopped : .failed
                    lastError = error is CancellationError ? nil : error
                    onStateChange?()
                }
                throw error
            }
        }
        starting = task
        onStateChange?()
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    package func stop() async throws {
        if let stopping { try await stopping.value; return }
        generation += 1
        let beginning = starting
        beginning?.cancel()
        let resizing = resizeOperation?.task
        resizing?.cancel()
        finishFrameWait(.failure(CancellationError()))
        resizeEligibilityTask?.cancel()
        resizeEligibilityTask = nil
        state = .stopping
        let task = Task { [self] in
            defer { stopping = nil }
            do {
                await finishResizeAdjustment()
                _ = try await recording.stop()
                await waitForCaptures()
                var failure: (any Error)?
                var cancellation: (any Error)?
                if starting != nil || resizeOperation != nil, let transport {
                    do { try await transport.stop() }
                    catch { failure = error }
                }
                do { try await resizing?.value }
                catch {
                    if error is CancellationError {
                        if cancellation == nil {
                            cancellation = error
                            if let cleanup = failure { failure = Self.combining(error, cleanup: cleanup) }
                        }
                    } else { failure = failure.map { Self.combining(error, cleanup: $0) } ?? error }
                }
                do { try await beginning?.value }
                catch {
                    if error is CancellationError {
                        if cancellation == nil {
                            cancellation = error
                            if let cleanup = failure { failure = Self.combining(error, cleanup: cleanup) }
                        }
                    } else { failure = failure.map { Self.combining(error, cleanup: $0) } ?? error }
                }
                // Startup can acquire resources after the early stop; finalize its retained owner after joining.
                generation += 1
                if let transport {
                    do { try await transport.stop(); self.transport = nil }
                    catch { failure = (failure ?? cancellation).map { Self.combining($0, cleanup: error) } ?? error }
                }
                if transport == nil {
                    do { try endResizeAssertion() }
                    catch { failure = (failure ?? cancellation).map { Self.combining($0, cleanup: error) } ?? error }
                }
                if let failure { throw failure }
                resizeTransport = nil
                resizeEligibility = .unavailable
                state = .stopped
                onStateChange?()
            } catch {
                lastError = error
                state = .failed
                onStateChange?()
                throw error
            }
        }
        stopping = task
        onStateChange?()
        try await task.value
    }

    /// Returns pixels copied from the remote screen, without rendering the local view hierarchy.
    package func captureScreenshot() async throws -> CGImage {
        guard state == .connected, !isChangingDisplay, let transport else {
            throw RemoteScreenError.unavailable("remote-screen-connection", "Connect the device screen before capturing it.")
        }
        capturesInFlight += 1
        defer {
            capturesInFlight -= 1
            if capturesInFlight == 0 {
                let waiters = captureWaiters
                captureWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
        }
        return try await transport.captureScreenshot()
    }

    /// Starts native recording with CoreDevice's default codec and mask policy.
    /// A nil identifier selects the active resize display, or CoreDevice's primary display.
    package func startRecording(displayUniqueID: String? = nil) async throws {
        guard state == .connected, !isChangingDisplay, let transport else {
            throw RemoteScreenError.unavailable("remote-screen-connection", "Connect the device screen before recording it.")
        }
        if let active = resizeSession?.displayUniqueID, let displayUniqueID, displayUniqueID != active {
            throw RemoteScreenError.configuration("remote-recording-display", "A recording must use the active app display.")
        }
        let identifier = displayUniqueID ?? resizeSession?.displayUniqueID
        try await recording.start { try await transport.startRecording(displayUniqueID: identifier) }
    }

    /// Finishes an active or pending recording. The returned data remains available in
    /// completedRecording until the caller saves it or explicitly discards it.
    @discardableResult
    package func stopRecording() async throws -> RemoteDeviceRecording? { try await recording.stop() }

    /// Releases the retained completed recording after saving or an explicit discard.
    package func discardCompletedRecording() { recording.discardCompleted() }

    /// Lists the Mac's screen-capture sources for choosing this device's source.
        package func availableCaptureSources() async throws -> [RemoteScreenCaptureSource] {
        try await captureSources.sources()
    }

    /// Chooses this device's capture source for later connections; reconnect to use it.
        package func chooseCaptureSource(_ source: RemoteScreenCaptureSource) {
        captureSources.choose(source, for: device.identifier)
        onStateChange?()
    }

    /// Releases inputs owned by this connection without disconnecting its screen.
    package func releaseInputs() async throws {
        try await transport?.releaseInputs()
    }

    /// Converts an AppKit window location to the screen's unit input coordinates.
    /// Returns nil before display geometry arrives or outside the display. Clamp an ongoing drag's
    /// final location to the display so its matching release can still be delivered.
    package func inputLocations(atWindowPoint point: CGPoint,
                               clampingToDisplay: Bool = false) -> RemoteDeviceInputLocations? {
        guard state == .connected, !isChangingDisplay else { return nil }
        let transform = frame.windowToModelTransform
        guard let locations = transport?.inputLocations(atWindowPoint: point.applying(transform),
                                                       clampingToDisplay: clampingToDisplay) else { return nil }
        return RemoteDeviceInputLocations(touch: locations.touch, pointer: locations.pointer,
                                          pointerTransform: transform.concatenating(locations.pointerTransform))
    }

    package func sendKey(_ usage: UInt16, state: RemoteDeviceButtonState) async throws {
        try await send(.key(usage, state))
    }

    package func movePointer(to point: CGPoint) async throws { try await send(.pointer(point)) }

    package func sendPointerButton(_ button: Int, phase: RemoteDevicePointerPhase, clicks: Int = 1,
                                  at point: CGPoint) async throws {
        try await send(.pointerButton(button, phase, clicks, point))
    }

    package func sendTouch(at point: CGPoint, secondPoint: CGPoint? = nil,
                          phase: RemoteDeviceTouchPhase, edge: RemoteDeviceTouchEdge = .none) async throws {
        try await send(.touch(point, secondPoint, phase, edge))
    }

    package func sendButton(usagePage: Int, usage: Int, state: RemoteDeviceButtonState) async throws {
        try await send(.button(usagePage, usage, state))
    }

    /// Sends a scroll or magnify event, including its phase and momentum, to the originating Mac trackpad's guest service.
    /// An event that no Mac HID service sent, such as a synthesized one, reaches no service. The gesture's first event
    /// places its hidden pointer using the screen's current input geometry. Later events keep that position.
    package func sendTrackpadGesture(_ event: NSEvent) async throws {
        let locations = inputLocations(atWindowPoint: event.locationInWindow)
        try await send(.trackpad(event, locations?.pointerTransform))
    }

    /// Sends a mouse event through UniversalHID, including the display geometry that maps its window location.
    /// Mouse movements and pointer buttons share the report route with trackpad gestures, as in Device Hub.
    package func sendPointerEvent(with event: NSEvent, at locations: RemoteDeviceInputLocations) async throws {
        var transform = locations.pointerTransform
        let mapped = event.locationInWindow.applying(transform)
        // A drag or release can leave the display while its pointer remains clamped to the edge.
        transform.tx += locations.pointer.x - mapped.x
        transform.ty += locations.pointer.y - mapped.y
        try await send(.pointerEvent(event, transform))
    }

    /// Shows the device's frame, whether or not its screen connects: around the display that the transport
    /// reports, or until then around the display that the device describes.
    private func prepareFrame() {
        guard framePreparation == nil, transport?.drawsDevice != true else { return }
        let reported = shownDisplay
        if let reported {
            guard reported != frame.display, reported != unframedDisplay else { return }
        } else {
            guard frame.chrome == nil else { return }
        }
        let startedConnected = state == .connected
        framePreparation = Task { [weak self, device, readDisplay] in
            defer {
                if let self {
                    self.framePreparation = nil
                    // An early metadata read can finish after the screen has established the device connection,
                    // and the transport can report a display while a frame is made.
                    if !startedConnected && self.state == .connected || self.shownDisplay != reported {
                        self.prepareFrame()
                    }
                }
            }
            do {
                let described = if let reported { reported } else { try await readDisplay(device) }
                guard let display = described else { return }
                guard let resources = try RemoteDeviceChromeResources(
                    display: display, productType: device.modelIdentifier)
                else {
                    if reported != nil { self?.leaveUnframed(display) }
                    return
                }
                let chrome = try await NativeDeviceChrome(resources: resources)
                try Task.checkCancellation()
                // A display reported meanwhile gets its own frame, and a transport that draws the device needs none.
                guard let self, self.shownDisplay == reported, self.transport?.drawsDevice != true else { return }
                chrome.onButton = { [weak self] event in
                    switch event {
                    case .pressed(let button, let state): self?.onFrameButton?(button.usagePage, button.usage, state)
                    case .failed(let error): self?.onFrameButtonFailure?(error)
                    }
                }
                self.frame.show(chrome, for: display)
                if let angle = self.displayAngle { self.frame.setAngle(angle, animated: false) }
                self.unframedDisplay = nil
                self.onStateChange?()
            } catch {
                guard !Task.isCancelled else { return }
                if let reported { self?.leaveUnframed(reported) }
                // The screen remains usable if its frame is unavailable.
                Self.logger.error("The device frame is unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// A reported display whose own frame is unavailable must not stay inside the frame of another display.
    private func leaveUnframed(_ display: RemoteDeviceDisplay) {
        guard shownDisplay == display else { return }
        unframedDisplay = display
        guard frame.chrome != nil else { return }
        frame.removeChrome()
        if let displayAngle { frame.setAngle(displayAngle, animated: false) }
        onStateChange?()
    }

    private static let logger = Logger(subsystem: "dev.lynnswap.NeoSimulator", category: "RemoteScreen")

    private func send(_ input: RemoteScreenInput) async throws {
        guard state == .connected, !isChangingDisplay, let transport else {
            throw RemoteScreenError.unavailable("remote-screen-connection", "Connect the device screen before sending input.")
        }
        try await transport.send(input)
    }

    private func receive(_ event: RemoteScreenTransportEvent) {
        switch event {
        case .connected:
            state = .connected
            // A connection tries again to make a frame that an earlier one could not make.
            unframedDisplay = nil
            prepareFrame()
        case .attributes(let attributes):
            videoAttributes = attributes
            if hasReceivedFrame { finishFrameWait(.success(())) }
        case .frameReceived:
            hasReceivedFrame = true
            if videoAttributes != nil { finishFrameWait(.success(())) }
        case .failure(let error):
            lastError = error
            state = .failed
            finishFrameWait(.failure(error))
            if resizeSession != nil, !isChangingDisplay { returnFromInvalidatedDisplay() }
        case .disconnected:
            state = .stopped
            finishFrameWait(.failure(RemoteScreenError.unavailable("remote-display-ended", "The display connection ended.")))
            if resizeSession != nil, !isChangingDisplay { returnFromInvalidatedDisplay() }
        case .inputGeometryChanged: break
        case .displayShown(let display):
            shownDisplay = display
            prepareFrame()
        case .displayAngle(let angle):
            displayAngle = angle
            // Another display's frame does not turn to this display's angle; this display's frame is shown at it.
            if !frameAwaitsShownDisplay { frame.setAngle(angle, animated: state == .connected) }
        case .inputCapabilitiesLost(let kinds): onInputCapabilitiesLost?(kinds)
        }
        onStateChange?()
    }

    private func observeResizability(_ source: any AppResizeTransport) async throws {
        let stream = try await source.eligibility()
        try Task.checkCancellation()
        guard resizeTransport === source, stopping == nil else { throw CancellationError() }
        resizeEligibilityTask = Task { [weak self, weak source] in
            do {
                for try await eligibility in stream {
                    guard !Task.isCancelled, let self, let source, self.resizeTransport === source else { return }
                    self.resizeEligibility = eligibility
                    self.onStateChange?()
                }
                try Task.checkCancellation()
                throw RemoteScreenError.unavailable("app-resize-observation", "App resize observation ended.")
            } catch {
                guard !Task.isCancelled, let self, let source, self.resizeTransport === source else { return }
                self.resizeTransport = nil
                self.resizeEligibility = .unavailable
                // A resized app reports the failure once its primary display returns.
                if self.resizeSession != nil {
                    self.lastError = error
                    self.returnFromInvalidatedDisplay()
                } else { self.reportResizeFailure(error) }
                self.onStateChange?()
            }
        }
    }

    /// Replaces the primary transport with the resize assertion's display. Accepted captures
    /// finish first; active or failed-stop recordings must be explicitly finished by the caller.
        package func startAppResize(size: CGSize, cornerRadius: CGFloat = 0) async throws {
        guard canResizeApp, resizeSession == nil, let resizeTransport else {
            throw RemoteScreenError.unavailable("app-resize", "The foreground app is not currently available for resizing.")
        }
        try await changeDisplay(intent: .startResize) { [self] in
            try await retireTransport()
            do {
                let assertion = try await resizeTransport.start(size: size, cornerRadius: cornerRadius)
                resizeSession = assertion
                appResizeGeometry = assertion.geometry
                frame.showsChrome = false
                try Task.checkCancellation()
                try observeResize(assertion)
                try await connectDisplay(assertion.displayUniqueID, waitForFrame: true)
            } catch {
                let original = error
                if stopping != nil { throw original }
                do {
                    try await retireTransport()
                    try endResizeAssertion()
                    // Disconnection owns restoration once it cancels this operation.
                    if stopping == nil {
                        try await Task { @MainActor [self] in try await connectDisplay(nil, waitForFrame: false) }.value
                    }
                } catch {
                    if stopping != nil, error is CancellationError { throw original }
                    throw Self.combining(original, cleanup: error)
                }
                throw original
            }
        }
    }

    /// Ends resizing and reconnects primary. A failed teardown retains its resources for retry.
        package func stopAppResize() async throws {
        guard canResizeApp, resizeSession != nil else {
            throw RemoteScreenError.unavailable("app-resize", "Finish recording before changing the app display.")
        }
        try await changeDisplay(intent: .restorePrimary) { [self] in try await restorePrimary(finalizeRecording: false) }
    }

    /// Requests native point geometry, keeping only the latest pending size. Accepted
    /// geometry comes from appResizeGeometry; adjustment errors go to onAppResizeFailure and lastError.
        package func resizeApp(to size: CGSize) {
        guard state == .connected, !isChangingDisplay, let assertion = resizeSession, let geometry = appResizeGeometry,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        pendingAppSize = CGSize(width: min(geometry.maximumSize.width, max(geometry.minimumSize.width, size.width)),
                                height: min(geometry.maximumSize.height, max(geometry.minimumSize.height, size.height)))
        guard resizeAdjustment == nil else { return }
        resizeAdjustment = Task { [weak self] in
            defer { if let self, self.resizeSession === assertion { self.resizeAdjustment = nil } }
            do {
                while !Task.isCancelled, let self, self.resizeSession === assertion,
                      let size = self.pendingAppSize, let geometry = self.appResizeGeometry {
                    self.pendingAppSize = nil
                    try await assertion.adjust(size: size, cornerRadius: geometry.cornerRadius)
                    try Task.checkCancellation()
                }
            } catch {
                guard !Task.isCancelled, let self, self.resizeSession === assertion else { return }
                self.pendingAppSize = nil
                self.reportResizeFailure(error)
                self.onStateChange?()
            }
        }
    }

    private func finishResizeAdjustment() async {
        pendingAppSize = nil
        let adjustment = resizeAdjustment
        adjustment?.cancel()
        await adjustment?.value
        resizeAdjustment = nil
    }

    private func changeDisplay(intent: ResizeOperation.Intent,
                               _ operation: @escaping @MainActor () async throws -> Void) async throws {
        guard resizeOperation == nil else { throw RemoteScreenError.unavailable("app-resize", "The display is already changing.") }
        lastError = nil
        let task = Task { [self] in
            defer { resizeOperation = nil; onStateChange?() }
            do {
                await finishResizeAdjustment()
                await prepareForDisplayChange?()
                try Task.checkCancellation()
                try await operation()
            } catch {
                if stopping == nil {
                    lastError = error is CancellationError ? nil : error
                    if state != .connected || resizeSession != nil { state = .failed }
                    onStateChange?()
                }
                throw error
            }
        }
        resizeOperation = ResizeOperation(intent: intent, task: task)
        onInputCapabilitiesLost?([.keyboard, .pointer, .digitizer, .button, .gesture])
        onStateChange?()
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func retireTransport() async throws {
        await waitForCaptures()
        generation += 1
        state = .connecting
        videoAttributes = nil
        hasReceivedFrame = false
        onStateChange?()
        finishFrameWait(.failure(CancellationError()))
        if let transport {
            try await transport.releaseInputs()
            try await transport.stop()
            self.transport = nil
        }
    }

    private func connectDisplay(_ identifier: String?, waitForFrame: Bool) async throws {
        generation += 1
        let token = generation
        let connection = try await makeTransport(device, frame.screen, identifier)
        transport = connection
        try Task.checkCancellation()
        guard generation == token, stopping == nil else { throw CancellationError() }
        try await connection.start { [weak self] event in
            guard let self, self.generation == token, self.stopping == nil else { return }
            self.receive(event)
        }
        try Task.checkCancellation()
        guard generation == token, stopping == nil else { throw CancellationError() }
        if waitForFrame { try await waitForFirstFrame() }
        guard generation == token, stopping == nil else { throw CancellationError() }
        guard state == .connected else {
            throw lastError ?? RemoteScreenError.unavailable("remote-display-ended", "The display connection ended while connecting.")
        }
    }

    private func observeResize(_ assertion: any AppResizeSession) throws {
        let stream = try assertion.updates()
        resizeUpdates = Task { [weak self, weak assertion] in
            do {
                for try await geometry in stream {
                    guard !Task.isCancelled, let self, self.resizeSession === assertion else { return }
                    self.appResizeGeometry = geometry
                    self.onStateChange?()
                }
            } catch {
                guard !Task.isCancelled, let self, self.resizeSession === assertion else { return }
                self.lastError = error
                self.returnFromInvalidatedDisplay()
            }
        }
        resizeInvalidation = Task { [weak self, weak assertion] in
            guard let assertion else { return }
            do { try await assertion.awaitInvalidation() }
            catch {
                guard !Task.isCancelled, let self, self.resizeSession === assertion else { return }
                self.lastError = error
            }
            guard !Task.isCancelled, let self, self.resizeSession === assertion else { return }
            self.returnFromInvalidatedDisplay()
        }
    }

    private func returnFromInvalidatedDisplay() {
        if let resizeOperation {
            switch resizeOperation.intent {
            case .startResize:
                resizeOperation.task.cancel()
                finishFrameWait(.failure(RemoteScreenError.unavailable("app-resize-ended", "The app resize session ended.")))
            case .restorePrimary: break
            }
            return
        }
        let cause = lastError
        Task { [weak self] in
            guard let self, self.resizeSession != nil, self.stopping == nil, self.resizeOperation == nil else { return }
            do {
                try await self.changeDisplay(intent: .restorePrimary) { [self] in
                    do {
                        try await restorePrimary(finalizeRecording: true)
                        lastError = cause
                        onStateChange?()
                    } catch { throw cause.map { Self.combining($0, cleanup: error) } ?? error }
                }
                if let cause, self.stopping == nil { self.onAppResizeFailure?(cause) }
            } catch {
                // The joined transition task publishes the failure through session state.
            }
        }
    }

    private func reportResizeFailure(_ error: any Error) {
        lastError = error
        onAppResizeFailure?(error)
    }

    private func restorePrimary(finalizeRecording: Bool) async throws {
        if finalizeRecording { _ = try await recording.stop() }
        try await retireTransport()
        try endResizeAssertion()
        try Task.checkCancellation()
        try await connectDisplay(nil, waitForFrame: false)
    }

    private func endResizeAssertion() throws {
        resizeUpdates?.cancel()
        resizeUpdates = nil
        resizeInvalidation?.cancel()
        resizeInvalidation = nil
        try resizeSession?.invalidate()
        resizeSession = nil
        appResizeGeometry = nil
        frame.showsChrome = true
    }

    private func waitForCaptures() async {
        if let id = UUID(uuidString: device.identifier) { await NativeScreenshotSaves.acquiring(on: id)?.value }
        if capturesInFlight != 0 { await withCheckedContinuation { captureWaiters.append($0) } }
    }

    private func waitForFirstFrame() async throws {
        guard state == .connected else {
            throw lastError ?? RemoteScreenError.unavailable("remote-display-ended", "The display connection ended before its first frame.")
        }
        if hasReceivedFrame, videoAttributes != nil { return }
        let identifier = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.finishFrameWait(.failure(RemoteScreenError.unavailable("remote-display-frame", "The app display did not provide a decoded frame.")), identifier: identifier)
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation {
                frameWaitIdentifier = identifier
                frameWaiter = $0
            }
        } onCancel: { Task { @MainActor [weak self] in self?.finishFrameWait(.failure(CancellationError()), identifier: identifier) } }
    }

    private func finishFrameWait(_ result: Result<Void, any Error>, identifier: UUID? = nil) {
        if let identifier, frameWaitIdentifier != identifier { return }
        let waiter = frameWaiter
        frameWaiter = nil
        frameWaitIdentifier = nil
        waiter?.resume(with: result)
    }

    package static func combining(_ error: any Error, cleanup: any Error) -> RemoteScreenError {
        .io("remote-screen-cleanup", "\(error.localizedDescription) Disconnecting the screen also failed: \(cleanup.localizedDescription)")
    }
}

package struct NativeTouchContact: Equatable {
    package let id: UInt8
    package var point: CGPoint
    package var isTouching: Bool
}

package enum RemoteScreenInput {
    case key(UInt16, RemoteDeviceButtonState)
    case pointer(CGPoint)
    case pointerButton(Int, RemoteDevicePointerPhase, Int, CGPoint)
    case touch(CGPoint, CGPoint?, RemoteDeviceTouchPhase, RemoteDeviceTouchEdge)
    case contacts([NativeTouchContact])
    case button(Int, Int, RemoteDeviceButtonState)
    /// UniversalHIDKit translates the AppKit event itself, as it does for Device Hub. A gesture that begins first moves the
    /// service's pointer where the transform, when there is one, maps the event's window location.
    case trackpad(NSEvent, CGAffineTransform?)
    /// A mouse movement or button event, with the transform from window locations to display pointer coordinates.
    case pointerEvent(NSEvent, CGAffineTransform)
}

package enum RemoteScreenTransportEvent {
    case connected, disconnected, frameReceived
    case inputGeometryChanged
    /// The transport shows this display of the device: its first, or another one than before, such as when a
    /// folding device was opened or closed.
    case displayShown(RemoteDeviceDisplay)
    /// The display's quarter-turn orientation, which also turns the device's frame.
    case displayAngle(CGFloat)
    case inputCapabilitiesLost(Set<RemoteDeviceInputKind>)
    case attributes(RemoteDeviceVideoAttributes)
    case failure(any Error)
}

@MainActor
package protocol RemoteScreenTransport: AnyObject {
    var inputCapabilities: Set<RemoteDeviceInputKind> { get }
    var nativeInputView: NSView? { get }
    /// Whether the transport's view shows the whole device, as DeviceKit's device view does. The session then
    /// puts no frame around it.
    var drawsDevice: Bool { get }
    /// DeviceKit's rotation and posture controls for the device that the transport's view draws.
    var nativePoseControls: NativeDevicePoseControls? { get }
    var visibleDisplays: [AnyHashable] { get }
    var canCaptureScreenshot: Bool { get }
    var canRecordScreen: Bool { get }
    func inputLocations(atWindowPoint point: CGPoint, clampingToDisplay: Bool) -> RemoteDeviceInputLocations?
    func captureScreenshot() async throws -> CGImage
    func startRecording(displayUniqueID: String?) async throws -> any RemoteScreenRecordingHandle
    func start(events: @escaping @MainActor (RemoteScreenTransportEvent) -> Void) async throws
    func send(_ input: RemoteScreenInput) async throws
    func releaseInputs() async throws
    func stop() async throws
}

extension RemoteScreenTransport {
    package var nativeInputView: NSView? { nil }
    package var drawsDevice: Bool { false }
    package var nativePoseControls: NativeDevicePoseControls? { nil }
    package var visibleDisplays: [AnyHashable] { [] }
    package var canCaptureScreenshot: Bool { false }
    package var canRecordScreen: Bool { false }
    package func startRecording(displayUniqueID: String?) async throws -> any RemoteScreenRecordingHandle {
        throw RemoteScreenError.unavailable("remote-screen-recording", "This device does not currently provide screen recording.")
    }
    package func inputLocations(atWindowPoint point: CGPoint, clampingToDisplay: Bool) -> RemoteDeviceInputLocations? { nil }
    package func captureScreenshot() async throws -> CGImage {
        throw RemoteScreenError.unavailable("remote-screen-capture", "This screen connection does not provide screenshot capture.")
    }
}
