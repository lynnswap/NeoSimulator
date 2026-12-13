import ABIBridge
import AppKit
import NeoSimulatorDeviceIO
import Observation
import ObservationBridge
import SwiftUI

/// Reads the same normalized display orientation used by DeviceKit's display and HID owners.
@MainActor
package final class CoreDeviceDisplayGeometry {
    package struct Bindings {
        let abis: [NativeSwiftType: NativeType]
        let readDeviceInfo: NativeSwiftMethod<() -> NativeSwiftValue>
        let readInitialDisplayInfo: NativeSwiftMethod<() async throws -> NativeSwiftValue>
        let readDisplayInfo: NativeSwiftMethod<() -> NativeSwiftValue?>
        let displays: NativeSwiftMethod<() -> [NativeSwiftValue]>
        let orientation: NativeSwiftMethod<() -> NativeSwiftValue?>
        let primary: NativeSwiftMethod<() -> Bool>
        let active: NativeSwiftMethod<() -> Bool?>
        let external: NativeSwiftMethod<() -> Bool>
        let type: NativeSwiftMethod<() -> NativeSwiftValue>
        let uniqueID: NativeSwiftMethod<() -> String?>
        let identifier: NativeSwiftMethod<() -> UInt32>
        let makeDisplay: NativeSwiftFunction<(NativeSwiftValue, NativeSwiftValue?) -> NativeSwiftValue>
        let normalizedOrientation: NativeSwiftMethod<() -> Measurement<UnitAngle>>
        let displaySize: NativeSwiftMethod<() -> NativeSwiftValue>
        let pointSize: NativeSwiftMethod<() -> CGSize>
        let pixelSize: NativeSwiftMethod<() -> CGSize>

        package init(runtime: ABIRuntime) async throws {
            let device = try await runtime.resolve(.swift(.type("CoreDevice.RemoteDevice")))
            readDeviceInfo = try await device.resolve(.swift(.getter("deviceInfo", as: (() -> NativeSwiftValue).self)))
            let info = try await runtime.resolve(.swift(.type("CoreDeviceProtocols.DeviceInfo")))
            let displayInfo = try await runtime.resolve(.swift(.type("CoreDevice.DisplayInfo")))
            let display = try await runtime.resolve(.swift(.type("CoreDevice.Display")))
            let displayType = try await runtime.resolve(.swift(.type("CoreDevice.Display.DisplayType")))
            let orientationInfo = try await runtime.resolve(.swift(.type("CoreDevice.OrientationInfo")))
            let normalized = try await runtime.resolve(.swift(.type("DeviceKit.DisplayInfo")))
            let size = try await runtime.resolve(.swift(.type("DeviceKit.DisplaySize")))
            let angle = try await runtime.resolve(.swift(.type("Foundation.Measurement", genericArguments: [.type(UnitAngle.self)])))
            // DeviceKit and CoreDevice's display structs and Foundation's Measurement are resilient values;
            // their exported getters and initializer use indirect storage across the framework boundary.
            // Metadata shows this for each receiver except DisplaySize, whose CGSize field alone can explain
            // its addressable-for-dependencies bit.
            let abis = try Dictionary(
                uniqueKeysWithValues: [displayInfo, display, displayType, orientationInfo, normalized, size, angle]
                .map { ($0, try NativeType.opaque(named: $0.name)) })
            self.abis = abis
            readInitialDisplayInfo = try await device.resolve(.swift(.getter("displayInfo",
                as: (() async throws -> NativeSwiftValue).self, valueABIs: abis)))
            readDisplayInfo = try await info.resolve(.swift(.getter("displayInfo", as: (() -> NativeSwiftValue?).self, valueABIs: abis)))
            displays = try await displayInfo.resolve(.swift(.getter("displays", as: (() -> [NativeSwiftValue]).self, valueABIs: abis)))
            orientation = try await displayInfo.resolve(.swift(.getter("orientation", as: (() -> NativeSwiftValue?).self, valueABIs: abis)))
            primary = try await display.resolve(.swift(.getter("primary", as: (() -> Bool).self, valueABIs: abis)))
            active = try await display.resolve(.swift(.getter("active", as: (() -> Bool?).self, valueABIs: abis)))
            external = try await display.resolve(.swift(.getter("external", as: (() -> Bool).self, valueABIs: abis)))
            type = try await display.resolve(.swift(.getter("type", as: (() -> NativeSwiftValue).self, valueABIs: abis)))
            uniqueID = try await display.resolve(.swift(.getter("uniqueId", as: (() -> String?).self, valueABIs: abis)))
            identifier = try await display.resolve(.swift(.getter("displayId", as: (() -> UInt32).self, valueABIs: abis)))
            makeDisplay = try await normalized.resolve(.swift(.initializer("init(display:orientation:)",
                as: ((NativeSwiftValue, NativeSwiftValue?) -> NativeSwiftValue).self, valueABIs: abis)))
            normalizedOrientation = try await normalized.resolve(.swift(.getter("normalizedCurrentOrientation",
                as: (() -> Measurement<UnitAngle>).self, valueABIs: abis)))
            displaySize = try await normalized.resolve(.swift(.getter("displaySize", as: (() -> NativeSwiftValue).self, valueABIs: abis)))
            pointSize = try await size.resolve(.swift(.getter("pointSize", as: (() -> CGSize).self,
                valueABIs: abis, receiverABI: abis[size])))
            pixelSize = try await size.resolve(.swift(.getter("pixelSize", as: (() -> CGSize).self,
                valueABIs: abis, receiverABI: abis[size])))
        }

        /// The display that shows the device's screen, among those CoreDevice reports.
        func shownDisplay(among displays: [NativeSwiftValue]) throws -> NativeSwiftValue? {
            DisplayState.shownIndex(among: try states(of: displays)).map { displays[$0] }
        }

        /// What decides whether each of the displays that CoreDevice reports shows the device's screen.
        func states(of displays: [NativeSwiftValue]) throws -> [DisplayState] {
            try displays.map {
                DisplayState(
                    identifier: try unsafe identifier.unsafeInvoke(on: $0),
                    // CoreDevice's display type has no raw value; its case is its description.
                    isBuiltIn: try unsafe type.unsafeInvoke(on: $0).withCopy { "\($0)" == "integrated" },
                    isActive: try unsafe active.unsafeInvoke(on: $0),
                    isExternal: try unsafe external.unsafeInvoke(on: $0),
                    isPrimary: try unsafe primary.unsafeInvoke(on: $0))
            }
        }
    }

    /// What decides whether a display shows the device's screen.
    package struct DisplayState {
        package let identifier: UInt32
        /// Whether the display is one of the device's own panels.
        package let isBuiltIn: Bool
        package let isActive: Bool?
        package let isExternal: Bool
        package let isPrimary: Bool

        package init(identifier: UInt32, isBuiltIn: Bool, isActive: Bool?, isExternal: Bool, isPrimary: Bool) {
            self.identifier = identifier
            self.isBuiltIn = isBuiltIn
            self.isActive = isActive
            self.isExternal = isExternal
            self.isPrimary = isPrimary
        }

        /// The display that shows the device's screen: the built-in display that its video carries, while the
        /// video shows which one. Otherwise it is the active built-in display, or the primary display when
        /// none reports that it is active. A folding device keeps its cover display primary while its inner
        /// display is the active one, and its video changes display before the active one does.
        package static func shownIndex(among displays: [DisplayState], carrying video: UInt32? = nil) -> Int? {
            if let video, let index = displays.firstIndex(where: { $0.isBuiltIn && $0.identifier == video }) {
                return index
            }
            return displays.firstIndex { $0.isActive == true && !$0.isExternal } ?? displays.firstIndex(where: \.isPrimary)
        }
    }

    private static var runtimeLoaded = false
    private let remote: CoreDeviceRemoteScreenDevice
    private let bindings: Bindings
    private let frame: FrameBindings
    private let displayUniqueID: String?
    private var update: (@MainActor (Result<RemoteScreenFramebuffer.Display?, any Error>) -> Void)?
    private var generation = 0
    private var observation: Task<Void, Never>?
    /// The built-in display whose pixels the device's video carries, while the video shows which one. The
    /// screen shows this display, ahead of the one that the device reports as active.
    package var videoDisplay: UInt32? {
        didSet { if videoDisplay != oldValue { reportDisplay() } }
    }

    isolated deinit { observation?.cancel() }

    package static func loadRuntime() async throws {
        guard !runtimeLoaded else { return }
        let url = try await deviceKitURL()
        guard !runtimeLoaded else { return }
        try await CoreDeviceRemoteScreenDevice.load(url.path)
        runtimeLoaded = true
    }

    @concurrent
    private static func deviceKitURL() async throws -> URL {
        let xcodeURL = try await CoreDeviceRuntime.uiXcodeURL()
        return xcodeURL.appendingPathComponent(ToolConstants.deviceKitPath)
            .appendingPathComponent("Versions/A/DeviceKit")
    }

    package init(remote: CoreDeviceRemoteScreenDevice, displayUniqueID: String? = nil) async throws {
        self.remote = remote
        self.displayUniqueID = displayUniqueID
        (bindings, frame) = try await remote.runtime.prepare { runtime in
            let bindings = try await Bindings(runtime: runtime)
            return (bindings, try await FrameBindings(runtime: runtime, abis: bindings.abis))
        }
    }

    package func start(update: @escaping @MainActor (Result<RemoteScreenFramebuffer.Display?, any Error>) -> Void) async throws {
        generation += 1
        observation?.cancel()
        observation = nil
        let token = generation
        self.update = update
        let initial = try await unsafe bindings.readInitialDisplayInfo.unsafeInvoke(on: remote.object)
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        try readAndObserve(generation: token, initial: project(initial))
    }

    package func stop() {
        generation += 1
        update = nil
        videoDisplay = nil
        observation?.cancel()
        observation = nil
    }

    /// Reports the display again, for a change that no device-info change announces.
    private func reportDisplay() {
        guard let update else { return }
        do {
            let info = try unsafe bindings.readDeviceInfo.unsafeInvoke(on: remote.object)
            // Without display info the observer's last report stands, and it reports again when the info arrives.
            guard let displayInfo = try unsafe bindings.readDisplayInfo.unsafeInvoke(on: info) else { return }
            update(.success(try project(displayInfo)))
        } catch {
            update(.failure(error))
        }
    }

    private func readAndObserve(generation token: Int, initial: RemoteScreenFramebuffer.Display? = nil) throws {
        guard generation == token, update != nil else { return }
        var initial = initial
        update?(.success(try read(initial: &initial)))
        // RemoteDevice publishes deviceInfoChanges; its snapshot getters do not register Swift Observation reads.
        observation = Task { [weak self, remote, initial] in
            var initial = initial
            let failure: any Error
            do {
                try await remote.followInfoChanges { [weak self] in
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.update?(Result { try self.read(initial: &initial) })
                }
                failure = RemoteScreenError.unavailable(
                    "remote-display-observation", "The device's display observation ended.")
            } catch { failure = error }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.update?(.failure(failure))
        }
    }

    private func read(initial: inout RemoteScreenFramebuffer.Display?) throws -> RemoteScreenFramebuffer.Display? {
        let info = try unsafe bindings.readDeviceInfo.unsafeInvoke(on: remote.object)
        // The async display-info request can finish before the device-info snapshot includes it.
        guard let displayInfo = try unsafe bindings.readDisplayInfo.unsafeInvoke(on: info) else { return initial }
        initial = nil
        return try project(displayInfo)
    }

    /// Reads what the device frame needs from a display, beyond the geometry the screen observes.
    package struct FrameBindings {
        let chromeIdentifier: NativeSwiftMethod<() -> String?>
        let maskIdentifier: NativeSwiftMethod<() -> String?>
        let scale: NativeSwiftMethod<() -> CGFloat>

        package init(runtime: ABIRuntime, abis: [NativeSwiftType: NativeType]) async throws {
            let display = try await runtime.resolve(.swift(.type("CoreDevice.Display")))
            let size = try await runtime.resolve(.swift(.type("DeviceKit.DisplaySize")))
            chromeIdentifier = try await display.resolve(.swift(.getter("chromeIdentifier", as: (() -> String?).self, valueABIs: abis)))
            maskIdentifier = try await display.resolve(.swift(.getter("framebufferMaskIdentifier", as: (() -> String?).self,
                valueABIs: abis)))
            scale = try await size.resolve(.swift(.getter("uiScale", as: (() -> CGFloat).self,
                valueABIs: abis, receiverABI: abis[size])))
        }
    }

    /// Reads the size and DeviceKit chrome identity of the display that shows the device's screen, without
    /// observing its orientation.
    package static func primaryDisplay(of remote: CoreDeviceRemoteScreenDevice) async throws -> RemoteDeviceDisplay? {
        try await loadRuntime()
        let (bindings, frame) = try await remote.runtime.prepare { runtime in
            let bindings = try await Bindings(runtime: runtime)
            let frame = try await FrameBindings(runtime: runtime, abis: bindings.abis)
            return (bindings, frame)
        }
        let info = try await unsafe bindings.readInitialDisplayInfo.unsafeInvoke(on: remote.object)
        guard let display = try bindings.shownDisplay(among: unsafe bindings.displays.unsafeInvoke(on: info))
        else { return nil }
        // DeviceKit's initializer consumes the CoreDevice display, so its identifiers are read first.
        let chrome = try unsafe frame.chromeIdentifier.unsafeInvoke(on: display)
        let mask = try unsafe frame.maskIdentifier.unsafeInvoke(on: display)
        let size = try unsafe bindings.displaySize.unsafeInvoke(on: bindings.makeDisplay.unsafeInvoke(display, nil))
        let pixels = try unsafe bindings.pixelSize.unsafeInvoke(on: size)
        let scale = try unsafe frame.scale.unsafeInvoke(on: size)
        guard pixels.width > 0, pixels.height > 0, scale > 0 else { return nil }
        return RemoteDeviceDisplay(pixelSize: pixels, scale: scale, chromeIdentifier: chrome, maskIdentifier: mask)
    }

    private func project(_ displayInfo: NativeSwiftValue) throws -> RemoteScreenFramebuffer.Display? {
        let candidates = try unsafe bindings.displays.unsafeInvoke(on: displayInfo)
        var builtIn: [RemoteScreenBuiltInDisplay] = []
        let found: NativeSwiftValue?
        if let displayUniqueID {
            found = try candidates.first(where: { try unsafe bindings.uniqueID.unsafeInvoke(on: $0) == displayUniqueID })
        } else {
            let states = try bindings.states(of: candidates)
            found = DisplayState.shownIndex(among: states, carrying: videoDisplay).map { candidates[$0] }
            let panels = states.indices.filter { states[$0].isBuiltIn }
            if panels.count > 1 {
                builtIn = try panels.map {
                    // DeviceKit's initializer consumes a display, and the shown one is read below.
                    let size = try unsafe bindings.displaySize.unsafeInvoke(
                        on: bindings.makeDisplay.unsafeInvoke(candidates[$0].copy(), nil))
                    return RemoteScreenBuiltInDisplay(
                        identifier: states[$0].identifier, pixelSize: try unsafe bindings.pixelSize.unsafeInvoke(on: size))
                }
            }
        }
        guard let display = found else { return nil }
        // DeviceKit's initializer consumes the CoreDevice display, so its identifiers are read first.
        let identifier = try unsafe bindings.identifier.unsafeInvoke(on: display)
        let isPrimary = try unsafe bindings.primary.unsafeInvoke(on: display)
        let chrome = try unsafe frame.chromeIdentifier.unsafeInvoke(on: display)
        let mask = try unsafe frame.maskIdentifier.unsafeInvoke(on: display)
        let value = try unsafe bindings.makeDisplay.unsafeInvoke(display, bindings.orientation.unsafeInvoke(on: displayInfo))
        let angle = try unsafe bindings.normalizedOrientation.unsafeInvoke(on: value).converted(to: .degrees).value
        let displaySize = try unsafe bindings.displaySize.unsafeInvoke(on: value)
        let size = try unsafe bindings.pointSize.unsafeInvoke(on: displaySize)
        guard size.width > 0, size.height > 0, angle.isFinite else { return nil }
        let pixels = try unsafe bindings.pixelSize.unsafeInvoke(on: displaySize)
        let scale = try unsafe frame.scale.unsafeInvoke(on: displaySize)
        return RemoteScreenFramebuffer.Display(size: size, angle: angle, identifier: identifier, isPrimary: isPrimary,
            frame: pixels.width > 0 && pixels.height > 0 && scale > 0
                ? RemoteDeviceDisplay(pixelSize: pixels, scale: scale, chromeIdentifier: chrome, maskIdentifier: mask)
                : nil,
            builtIn: builtIn)
    }
}

/// Owns DeviceKit's complete device composition, including the display providers and input view.
@MainActor
package final class NativeDeviceCanvas {
    package let view: NSView
    package let poseControls: NativeDevicePoseControls
    /// The guest's buttons; DeviceKit's view owns the touches.
    package let buttons: NativeDeviceScreenInput
    private let hosting: NativeCanvasHostingView
    private let presentation: NativeCanvasPresentation
    private let values: [NativeSwiftValue]
    private let readCaptureDisplayID: () throws -> UInt32
    package var naturalSize: CGSize { presentation.naturalSize }
    package var captureDisplayID: UInt32 { get throws { try readCaptureDisplayID() } }
    package var visibleDisplays: [AnyHashable] { presentation.visibleDisplays }
    package var onSizeChange: (() -> Void)?

    package var inputView: NSView {
        hosting.inputView {
            NSStringFromClass(type(of: $0)) == "CoreDevicePopDeviceKitExtension.RealityRendererHostView"
        }
    }

    package struct Bindings {
        let make: NativeSwiftFunction<(UUID) -> NativeSwiftValue>
        let start: NativeSwiftMethod<(NativeSwiftValue) -> NativeSwiftValue>
        let chrome: NativeSwiftMethod<(NativeSwiftValue) -> NativeSwiftValue>
        let behavior: NativeSwiftValue
        let visible: NativeSwiftValue
        let hidden: NativeSwiftValue
        package let canvasPath: WritableKeyPath<EnvironmentValues, Bool>
        package let zoomPath: WritableKeyPath<EnvironmentValues, CGFloat>
        let environmentValues: [NativeSwiftValue]

        package init(runtime: ABIRuntime) async throws {
            let type = try await runtime.resolve(.swift(.type("DeviceKit.DeviceView")))
            let make = try await type.resolve(.swift(.initializer("init(deviceIdentifier:)",
                as: ((UUID) -> NativeSwiftValue).self, valueABIs: [type: try .opaque(named: type.name)])))
            let behaviorType = try await runtime.resolve(.swift(.type("DeviceKit.DeviceView.AutoStartBehavior")))
            let start = try await type.resolve(.swift(.method("liveDeviceAutoStart(_:)",
                as: ((NativeSwiftValue) -> NativeSwiftValue).self,
                valueABIs: [behaviorType: try .opaque(named: behaviorType.name), type: try .opaque(named: type.name)])))
            let visibilityType = try await runtime.resolve(.swift(.type("SwiftUI.Visibility")))
            let chrome = try await type.resolve(.swift(.method("chromeVisibility(_:)",
                as: ((NativeSwiftValue) -> NativeSwiftValue).self,
                valueABIs: [visibilityType: try .opaque(named: visibilityType.name), type: try .opaque(named: type.name)])))
            let environment = try await runtime.resolve(.swift(.type("SwiftUI.EnvironmentValues")))
            let bool = try await runtime.resolve(.swift(.type("Swift.Bool")))
            let canvasKey = try await environment.resolve(.swift(.writableKeyPath(
                "(extension in DeviceKit):SwiftUI.EnvironmentValues.isInDeviceCanvas", valueType: bool)))
            let scalar = try await runtime.resolve(.swift(.type("CoreGraphics.CGFloat")))
            let zoomKey = try await environment.resolve(.swift(.writableKeyPath(
                "(extension in DeviceKit):SwiftUI.EnvironmentValues.deviceCanvasZoom", valueType: scalar)))
            guard let canvasPath = try canvasKey.withCopy({ $0 as? WritableKeyPath<EnvironmentValues, Bool> }),
                  let zoomPath = try zoomKey.withCopy({ $0 as? WritableKeyPath<EnvironmentValues, CGFloat> }) else {
                throw RemoteScreenError.unavailable("native-device-environment", "DeviceKit's canvas environment is unavailable.")
            }
            self.make = make
            self.start = start
            self.chrome = chrome
            behavior = try behaviorType.makeEnumCase(named: "yes")
            visible = try visibilityType.makeEnumCase(named: "visible")
            hidden = try visibilityType.makeEnumCase(named: "hidden")
            self.canvasPath = canvasPath
            self.zoomPath = zoomPath
            environmentValues = [canvasKey, zoomKey]
        }
    }

    /// Waits for the CoreDevice record that identifies this simulator to DeviceKit.
    /// Surrounding controls connect independently. `lookUp` returns a caller-owned Mach send right.
    package static func connect(record: CoreDeviceSimulatorRecord,
                                pointsPerInch: CGFloat?,
                                lookUp: @escaping @MainActor (String) async throws -> UInt32) async throws -> NativeDeviceCanvas {
        try await CoreDeviceRuntime.loadDeviceKit()
        let remote = try await record.record(limit: DeviceOperationLimit.coreDeviceRecord)
        return try await connect(remote: remote, pointsPerInch: pointsPerInch,
            buttons: NativeDeviceScreenInput(input: GuestButtonInput { try await SimulatorGuestHID(lookUp: lookUp) }))
    }

    /// Composes DeviceKit's view of a device that CoreDevice knows. DeviceKit must be loaded.
    /// - Parameter buttons: Sends the device's buttons; DeviceKit's view owns the touches.
    package static func connect(remote: CoreDeviceRemoteScreenDevice, pointsPerInch: CGFloat? = nil,
                                buttons: NativeDeviceScreenInput) async throws -> NativeDeviceCanvas {
        guard let uuid = UUID(uuidString: remote.identifier) else {
            throw RemoteScreenError.unavailable("native-device-canvas", "CoreDevice's record of this device has no device identifier for DeviceKit.")
        }
        let bindings = try await ABIRuntime.shared.prepare { try await Bindings(runtime: $0) }
        let base = try unsafe bindings.make.unsafeInvoke(uuid)
        let activation = try unsafe bindings.start.unsafeInvoke(on: base, bindings.behavior)
        let shown = try unsafe bindings.chrome.unsafeInvoke(on: base, bindings.visible)
        let hidden = try unsafe bindings.chrome.unsafeInvoke(on: base, bindings.hidden)
        func content(_ value: NativeSwiftValue) throws -> AnyView {
            try value.withCopy { raw in
                guard let content = raw as? any View else {
                    throw RemoteScreenError.unavailable("native-device-view", "DeviceKit returned a value that is not a SwiftUI view.")
                }
                return AnyView(content)
            }
        }
        func activated(_ content: AnyView) throws -> AnyView {
            try activation.withCopy { raw in
                guard let modified = raw as? any NativeCanvasModifier else {
                    throw RemoteScreenError.unavailable("native-device-activation", "DeviceKit returned an unsupported activation modifier.")
                }
                return modified.apply(to: content)
            }
        }
        try Task.checkCancellation()
        let presentation = NativeCanvasPresentation()
        let root = NativeCanvasRoot(presentation: presentation, shown: try activated(content(shown)),
            hidden: try activated(content(hidden)), canvasPath: bindings.canvasPath, zoomPath: bindings.zoomPath)
        let captureDisplay: () throws -> UInt32
        do { captureDisplay = try await captureDisplayReader(remote: remote) }
        catch is CancellationError { throw CancellationError() }
        catch { captureDisplay = { throw error } }
        // Device Hub passes this preference from DeviceView to its camera. In particular it changes when a Duo folds.
        func trackDisplays<Key: PreferenceKey>(_ key: Key.Type) -> AnyView {
            AnyView(
                root.backgroundPreferenceValue(key) { value in
                    Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                        .onChange(of: value as? [AnyHashable] ?? [], initial: true) { _, displays in
                            if presentation.visibleDisplays != displays { presentation.visibleDisplays = displays }
                        }
                })
        }
        let key = _typeByName("9DeviceKit38VisibleDisplayIdentifiersPreferenceKeyV") as? any PreferenceKey.Type
        let canvas = key.map { trackDisplays($0) } ?? AnyView(root)
        return NativeDeviceCanvas(
            root: canvas, presentation: presentation,
            pointsPerInch: pointsPerInch,
            frameMargin: { try await frameMargin(remote: remote) },
            poseControls: NativeDevicePoseControls(deviceIdentifier: uuid),
            buttons: buttons,
            captureDisplay: captureDisplay, values: [base, activation, shown, hidden] + bindings.environmentValues)
    }

    /// Reserve the installed artwork's bezel and physical buttons around each projected screen.
    /// Zero means no chrome is declared. Nil preserves the full canvas if declared artwork cannot be measured.
    private static func frameMargin(remote: CoreDeviceRemoteScreenDevice) async throws -> CGFloat? {
        let (bindings, frame) = try await remote.runtime.prepare { runtime in
            let bindings = try await CoreDeviceDisplayGeometry.Bindings(runtime: runtime)
            let frame = try await CoreDeviceDisplayGeometry.FrameBindings(runtime: runtime, abis: bindings.abis)
            return (bindings, frame)
        }
        let (changes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        defer { continuation.finish() }
        var iterator = changes.makeAsyncIterator()
        var displays: [NativeSwiftValue] = []
        while displays.isEmpty {
            try Task.checkCancellation()
            let result = try withPortableObservationTracking(options: .didSet) { () throws -> [NativeSwiftValue] in
                let info = try unsafe bindings.readDeviceInfo.unsafeInvoke(on: remote.object)
                guard let info = try unsafe bindings.readDisplayInfo.unsafeInvoke(on: info) else { return [] }
                return try unsafe bindings.displays.unsafeInvoke(on: info)
            } onChange: { _ in continuation.yield(()) }
            displays = result.value
            if displays.isEmpty {
                if let error = result.error { throw error }
                guard await iterator.next() != nil else { throw CancellationError() }
            }
        }
        var margin: CGFloat = 0
        for display in displays {
            let chromeIdentifier = try unsafe frame.chromeIdentifier.unsafeInvoke(on: display)
            guard chromeIdentifier != nil else { continue }
            let size = try unsafe bindings.displaySize.unsafeInvoke(on: bindings.makeDisplay.unsafeInvoke(display, nil))
            let descriptor = RemoteDeviceDisplay(pixelSize: try unsafe bindings.pixelSize.unsafeInvoke(on: size),
                scale: try unsafe frame.scale.unsafeInvoke(on: size), chromeIdentifier: chromeIdentifier, maskIdentifier: nil)
            guard let resources = try RemoteDeviceChromeResources(display: descriptor, productType: nil) else { return nil }
            let chrome = try await NativeDeviceChrome(resources: resources)
            let points = CGSize(width: descriptor.pixelSize.width / descriptor.scale,
                                height: descriptor.pixelSize.height / descriptor.scale)
            guard let layout = try chrome.layout(for: descriptor,
                fitting: CGSize(width: points.width * 2, height: points.height * 2)) else { return nil }
            let scale = layout.screen.width / points.width
            margin = max(margin, max(layout.screen.minX, layout.screen.minY,
                layout.size.width - layout.screen.maxX, layout.size.height - layout.screen.maxY) / scale)
        }
        return margin
    }

    /// Reads the display when a capture starts: CoreDevice may report no displays until it finds the booted device.
    private static func captureDisplayReader(remote: CoreDeviceRemoteScreenDevice) async throws -> () throws -> UInt32 {
        let runtime = remote.runtime
        let infoType = try await runtime.resolve(.swift(.type("CoreDeviceProtocols.DeviceInfo")))
        let displayInfo = try await runtime.resolve(.swift(.type("CoreDevice.DisplayInfo")))
        let display = try await runtime.resolve(.swift(.type("CoreDevice.Display")))
        let abis = try Dictionary(uniqueKeysWithValues: [displayInfo, display]
            .map { ($0, try NativeType.opaque(named: $0.name)) })
        let deviceInfo = try await remote.type.resolve(.swift(.getter("deviceInfo", as: (() -> NativeSwiftValue).self)))
        let current = try await infoType.resolve(.swift(.getter("displayInfo", as: (() -> NativeSwiftValue?).self, valueABIs: abis)))
        let displays = try await displayInfo.resolve(.swift(.getter("displays", as: (() -> [NativeSwiftValue]).self, valueABIs: abis)))
        let active = try await display.resolve(.swift(.getter("active", as: (() -> Bool?).self, valueABIs: abis)))
        let external = try await display.resolve(.swift(.getter("external", as: (() -> Bool).self, valueABIs: abis)))
        let identifier = try await display.resolve(.swift(.getter("displayId", as: (() -> UInt32).self, valueABIs: abis)))
        return {
            let info = try unsafe deviceInfo.unsafeInvoke(on: remote.object)
            guard let current = try unsafe current.unsafeInvoke(on: info) else {
                throw RemoteScreenError.unavailable("capture-display", "CoreDevice reports no display information for this simulator.")
            }
            for display in try unsafe displays.unsafeInvoke(on: current) {
                if try unsafe active.unsafeInvoke(on: display) == true,
                   try unsafe !external.unsafeInvoke(on: display) {
                    return try unsafe identifier.unsafeInvoke(on: display)
                }
            }
            throw RemoteScreenError.unavailable("capture-display", "The device has no active integrated display to capture.")
        }
    }

    private init(root: AnyView, presentation: NativeCanvasPresentation, pointsPerInch: CGFloat?,
                 frameMargin: @escaping @MainActor () async throws -> CGFloat?,
                 poseControls: NativeDevicePoseControls,
                 buttons: NativeDeviceScreenInput, captureDisplay: @escaping () throws -> UInt32, values: [NativeSwiftValue]) {
        hosting = NativeCanvasHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.clipsToBounds = true
        self.presentation = presentation
        self.poseControls = poseControls
        self.buttons = buttons
        readCaptureDisplayID = captureDisplay
        self.values = values
        view = hosting
        hosting.projection = NativeCanvasProjection(hosting: hosting, presentation: presentation,
            pointsPerInch: pointsPerInch, frameMargin: frameMargin)
        hosting.contentSize = { CGSize(width: presentation.naturalSize.width * presentation.zoom,
                                       height: presentation.naturalSize.height * presentation.zoom) }
        presentation.onSizeChange = { [weak self] in
            self?.hosting.invalidateIntrinsicContentSize()
            self?.onSizeChange?()
        }
    }

    package func setChromeVisible(_ visible: Bool) {
        presentation.showsChrome = visible
        hosting.projection?.invalidate()
    }
    /// Scales the measured composition, keeping AppKit-backed layout unchanged.
    /// A magnified composition is in a canvas viewport, which places the device's scaled frame itself: the view
    /// extends `canvasOutset` beyond that frame on every side, and the composition may draw beyond the view. With
    /// nil magnification, the device is centered at its natural size, which has that room in it.
    package func setMagnification(_ magnification: CGFloat?) {
        guard presentation.magnification != magnification else { return }
        let entersOrLeavesViewport = (presentation.magnification == nil) != (magnification == nil)
        presentation.magnification = magnification
        // Whoever moves the canvas into or out of a viewport fits it there, so the natural size changes silently.
        if entersOrLeavesViewport { hosting.invalidateIntrinsicContentSize() }
        // A picture on its way to another zoom is larger or smaller than the frame it will have. What magnifies the
        // composition clips it to its own viewport.
        hosting.clipsToBounds = magnification == nil
        hosting.projection?.scaleChanged()
    }
    /// How far the view of a magnified composition extends beyond the device's frame: the room that DeviceKit's
    /// controls beside the device's buttons take.
    package var canvasOutset: CGFloat { presentation.canvasOutset }
    /// The device's rectangle in the view.
    package var deviceFrame: NSRect {
        let outset = presentation.magnification == nil ? 0 : presentation.canvasOutset
        return view.bounds.insetBy(dx: outset, dy: outset)
    }
    package func setZoom(_ zoom: CGFloat) {
        guard presentation.zoom != zoom else { return }
        presentation.zoom = zoom
        hosting.invalidateIntrinsicContentSize()
        hosting.projection?.scaleChanged()
    }
    package func disconnect() {
        hosting.projection = nil
        poseControls.disconnect()
        hosting.content = nil
        hosting.rootView = AnyView(EmptyView())
    }
}

@MainActor
package final class NativeCanvasHostingView: NSHostingView<AnyView> {
    package var content: AnyView?
    package var contentSize: (() -> CGSize)?
    package var projection: NativeCanvasProjection?
    private weak var hostingWindow: NSWindow?
    private var screenObserver: (any NSObjectProtocol)?
    private var modifierMonitor: Any?
    /// The last modifier change for this view's window that named its key, which a keyboard sent.
    private var keyboardModifierChange: NSEvent?
    package override var intrinsicContentSize: NSSize { contentSize?() ?? super.intrinsicContentSize }
    package required init(rootView: AnyView) { content = rootView; super.init(rootView: rootView) }
    package required init?(coder: NSCoder) { nil }
    /// Focus can be requested immediately after attachment, before SwiftUI creates the replacement input views.
    package func inputView(where matches: (NSView) -> Bool) -> NSView {
        layoutSubtreeIfNeeded()
        func find(in view: NSView) -> NSView? {
            if matches(view) { return view }
            for child in view.subviews {
                if let input = find(in: child) { return input }
            }
            return nil
        }
        return find(in: self) ?? self
    }
    package override func layout() {
        super.layout()
        projection?.invalidate()
    }
    isolated deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
    }
    /// The modifier change to dispatch for `event`: the one that the canvas with the keyboard gives DeviceKit's views,
    /// or `event` itself when no canvas has the keyboard.
    ///
    /// DeviceKit takes modifier changes in an event monitor of its own, so NeoSimulator's application calls this before
    /// it dispatches the event to any monitor. In an application that does not, the canvas's own monitor gives
    /// DeviceKit the change only when it runs before DeviceKit's.
    package static func modifierChange(dispatching event: NSEvent) -> NSEvent {
        var view = event.window?.firstResponder as? NSView
        while let current = view {
            if let canvas = current as? NativeCanvasHostingView { return canvas.modifierChange(for: event) }
            view = current.superview
        }
        return event
    }
    /// The modifier change to give DeviceKit's views for `event`.
    ///
    /// macOS reports the modifiers released while a system shortcut such as ⌘⇧5 held the keyboard as one change that
    /// names no key and comes from no keyboard. DeviceKit's views release nothing for it, so the device would take each
    /// later tap as one with those modifiers until a keyboard's next modifier change. Such a change for those views
    /// becomes one from the keyboard whose modifiers changed last, which carries the same modifiers.
    package func modifierChange(for event: NSEvent) -> NSEvent {
        guard let window, event.window === window else { return event }
        guard event.keyCode == 0 else {
            keyboardModifierChange = event
            return event
        }
        guard let responder = window.firstResponder as? NSView,
              responder.isDescendant(of: self), let change = keyboardModifierChange?.cgEvent?.copy() else { return event }
        change.flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        change.timestamp = CGEventTimestamp(event.timestamp * 1_000_000_000)
        return NSEvent(cgEvent: change) ?? event
    }
    package override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        projection?.invalidate()
    }
    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        let projection = projection
        screenObserver = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) {
                [weak projection] _ in projection?.invalidate()
            }
        }
        projection?.invalidate()
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
        keyboardModifierChange = nil
        modifierMonitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.modifierChange(for: event) ?? event
        }
        // DeviceKit unregisters the Pop canvas's input surfaces when it leaves a window. A retained SwiftUI graph
        // does not register them on return, so every new attachment needs fresh representable views.
        guard let window else {
            hostingWindow = nil
            rootView = AnyView(EmptyView())
            return
        }
        guard let content, hostingWindow !== window else { return }
        hostingWindow = window
        rootView = AnyView(content.id(UUID()))
    }
}

/// DeviceKit's 3D canvas includes a large, fixed rendering surface, in which it draws its device at the canvas's
/// zoom. Its screen layers carry the projected geometry, including perspective and posture, independently of the
/// surrounding SwiftUI layout.
///
/// The projection asks DeviceKit for the zoom of the app's scale, and DeviceKit moves its picture there itself, drawn
/// at the display's resolution. While it moves, its layers do not show what the device covers at a zoom of 1, so the
/// projection reads the viewport again once the picture has arrived.
@MainActor
package final class NativeCanvasProjection {
    private weak var hosting: NativeCanvasHostingView?
    private let presentation: NativeCanvasPresentation
    private let pointsPerInch: CGFloat?
    private let findScreenLayers: @MainActor (NSView) -> [CALayer]
    private let readFrameMargin: @MainActor () async throws -> CGFloat?
    private var frameMargin: CGFloat?
    private var marginTask: Task<Void, Never>?
    private var layers: [CALayer] = []
    private var observations: [NSKeyValueObservation] = []
    private var rest: Task<Void, Never>?
    /// What the screen layers last showed of the device's screens, at whatever zoom DeviceKit had drawn them.
    private var shown: CGRect?
    /// How long the screen layers must keep still before a picture that DeviceKit was moving counts as arrived.
    private static let restTime = Duration.milliseconds(150)

    /// - Parameter screenLayers: Finds the layers that carry the screens' projected geometry in the hosted views.
    package init(hosting: NativeCanvasHostingView, presentation: NativeCanvasPresentation,
                 pointsPerInch: CGFloat?, frameMargin: @escaping @MainActor () async throws -> CGFloat?,
                 screenLayers: @escaping @MainActor (NSView) -> [CALayer] = NativeCanvasProjection.deviceKitScreenLayers) {
        self.hosting = hosting
        self.presentation = presentation
        self.pointsPerInch = pointsPerInch.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        readFrameMargin = frameMargin
        findScreenLayers = screenLayers
    }

    /// The layers of DeviceKit's screens in a view's subtree.
    package static func deviceKitScreenLayers(in view: NSView) -> [CALayer] {
        if NSStringFromClass(type(of: view)).hasPrefix("_TtGC31CoreDevicePopDeviceKitExtension19ScreenLayerHostView") {
            return view.subviews.compactMap(\.layer)
        }
        return view.subviews.flatMap { deviceKitScreenLayers(in: $0) }
    }

    isolated deinit {
        marginTask?.cancel()
        rest?.cancel()
    }

    package func update() {
        guard let hosting else { return }
        let current = findScreenLayers(hosting)
        if current != layers {
            layers = current
            // A graph that DeviceKit rebuilt draws its device at the zoom it finds, without moving there.
            changePicture { $0.arrived() }
            observations = current.flatMap { layer in
                [layer.observe(\.transform) { @Sendable [weak self] _, _ in self?.invalidate() },
                 layer.observe(\.bounds) { @Sendable [weak self] _, _ in self?.invalidate() },
                 layer.observe(\.position) { @Sendable [weak self] _, _ in self?.invalidate() },
                 layer.observe(\.anchorPoint) { @Sendable [weak self] _, _ in self?.invalidate() },
                 layer.observe(\.isHidden) { @Sendable [weak self] _, _ in self?.invalidate() }]
            }
            let parents = Set(current.compactMap(\.superlayer))
            observations += parents.map { parent in
                parent.observe(\.bounds) { @Sendable [weak self] _, _ in self?.invalidate() }
            }
            if frameMargin == nil { loadFrameMargin() }
        }
        // A rebuilding graph has no screen layers yet. Keep its last frame instead of briefly fitting the full
        // rendering surface; the new layers will supply their geometry when they arrive.
        guard !current.isEmpty, let screen = hosting.window?.screen else { return }
        // Keep the complete canvas while its bezel is unknown. Frameless displays need no artwork,
        // and point conversion is independent of either measurement.
        let surface = Self.renderingSurface(in: hosting)?.bounds.size
        let pointScale = pointsPerInch.map { $0 / Self.hostDensity(on: screen) } ?? 1
        // The screens alone show how far the picture has come, before the bezel's width is known as well.
        let shown = Self.viewport(for: current, frameMargin: 0)
        // SwiftUI lays the view out for each change of the picture, and each layout reads the layers again. Only a
        // reading that differs puts off the rest, or a picture whose device changed its posture would never arrive.
        if shown != self.shown || pointScale != presentation.pointScale || surface != presentation.surfaceSize {
            self.shown = shown
            awaitRest()
        }
        if presentation.surfaceSize != surface { presentation.surfaceSize = surface }
        // The scale, the display and the device's reach in the surface each change the zoom to ask for. DeviceKit
        // draws the device at another size on a display of another density, whatever the zoom.
        let changesDisplay = pointScale != presentation.pointScale
        defer {
            followScale()
            if changesDisplay { changePicture { $0.loseExtent() } }
        }
        if presentation.picture.isMoving {
            // DeviceKit is on its way to another zoom, so its layers show how far it has come, not what the device
            // covers. The viewport is read again when the picture arrives. The device's size on another display
            // does not wait for it.
            if pointScale != presentation.pointScale {
                presentation.pointScale = pointScale
                presentation.onSizeChange?()
            }
            return
        }
        // A device without its bezel has no buttons to show controls for.
        let controlMargin = presentation.showsChrome
            ? surface.map { Self.hoverControlMargin(renderingHeight: $0.height) } ?? 0 : 0
        let viewport = Self.viewport(for: current, frameMargin: frameMargin, showsChrome: presentation.showsChrome,
            zoom: presentation.picture.zoom)
        let isSame = pointScale == presentation.pointScale && controlMargin == presentation.controlMargin
        if let previous = presentation.viewport, let viewport,
           abs(viewport.minX - previous.minX) <= 0.25, abs(viewport.minY - previous.minY) <= 0.25,
           abs(viewport.width - previous.width) <= 0.25, abs(viewport.height - previous.height) <= 0.25,
           isSame { return }
        if viewport == nil, presentation.viewport == nil, isSame { return }
        presentation.viewport = viewport
        presentation.pointScale = pointScale
        presentation.controlMargin = controlMargin
        presentation.onSizeChange?()
    }

    nonisolated package func invalidate() {
        // A native frame updates several layers together. Read them after that update completes.
        Task { @MainActor [weak self] in self?.update() }
    }

    /// The app shows the device at another scale.
    package func scaleChanged() { followScale() }

    /// Asks DeviceKit for the zoom of the app's scale, which it moves its picture to.
    private func followScale() {
        let zoom = presentation.preferredZoom
        guard zoom != presentation.picture.askedZoom else { return }
        changePicture { $0.ask(for: zoom, from: shown?.size) }
        // A picture that DeviceKit has no way to go has arrived, though no layer changes.
        awaitRest()
    }

    private func awaitRest() {
        rest?.cancel()
        rest = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.restTime)) != nil else { return }
            self?.rested()
        }
    }

    /// The screen layers have kept still.
    private func rested() {
        rest = nil
        guard presentation.picture.isMoving, let extent = shown?.size else { return }
        changePicture { $0.rested(at: extent) }
        // What the device covers in a picture that has arrived is read now.
        if !presentation.picture.isMoving { update() }
    }

    /// Changes the picture where it differs. Every change of it has SwiftUI lay the view out again.
    private func changePicture(_ change: (inout NativeCanvasPicture) -> Void) {
        var picture = presentation.picture
        change(&picture)
        if picture != presentation.picture { presentation.picture = picture }
    }

    private func loadFrameMargin() {
        marginTask?.cancel()
        let read = readFrameMargin
        marginTask = Task { [weak self] in
            let margin = try? await read()
            guard !Task.isCancelled, let self else { return }
            frameMargin = margin
            update()
        }
    }

    /// What the device covers at a canvas zoom of 1, from screen layers that DeviceKit placed at `zoom`.
    /// Coordinates are relative to the rendering surface's center, independent of SwiftUI's layout timing.
    package static func viewport(for layers: [CALayer], frameMargin: CGFloat?,
                                 showsChrome: Bool = true, zoom: CGFloat = 1) -> CGRect? {
        guard let margin = showsChrome ? frameMargin : 0 else { return nil }
        var result = CGRect.null
        for layer in layers where !layer.isHidden {
            guard let parent = layer.superlayer else { continue }
            let projected = layer.convert(layer.bounds.insetBy(dx: -margin, dy: -margin), to: parent)
                .offsetBy(dx: -parent.bounds.midX, dy: -parent.bounds.midY)
            guard !projected.isEmpty, projected.origin.x.isFinite, projected.origin.y.isFinite,
                  projected.width.isFinite, projected.height.isFinite else { continue }
            result = result.union(projected)
        }
        guard !result.isNull, zoom > 0 else { return nil }
        // DeviceKit zooms around the surface's center.
        return result.applying(CGAffineTransform(scaleX: 1 / zoom, y: 1 / zoom))
    }

    /// The view that DeviceKit draws its device in.
    private static func renderingSurface(in view: NSView) -> NSView? {
        if NSStringFromClass(type(of: view)) == "CoreDevicePopDeviceKitExtension.RealityRendererHostView" { return view }
        return view.subviews.lazy.compactMap { renderingSurface(in: $0) }.first
    }

    /// The room around the device that the pop renderer's controls beside the device's buttons take.
    ///
    /// The renderer sizes its icons against the full rendering surface, not the cropped screens or the canvas's zoom.
    /// The room has their outward gap, reveal travel, occlusion clearance and hit radius, even while they are
    /// hidden. Reading animated icon bounds would resize the canvas on hover and miss uninitialized icons.
    package static func hoverControlMargin(renderingHeight: CGFloat) -> CGFloat {
        let diameter = renderingHeight * 0.013
        let radius = diameter / 2
        let gap = diameter * (0.4 + 0.15)
        let revealTravel = diameter * 0.4
        let occlusionClearance = radius * 2
        let hitRadius = radius * 1.8
        let revealHalo = diameter * 0.15
        return radius + gap + revealTravel + occlusionClearance + hitRadius + revealHalo
    }

    private static func hostDensity(on screen: NSScreen?) -> CGFloat {
        // Match DeviceKit's physical-size projection, including its fallback for virtual displays.
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let mode = CGDisplayCopyDisplayMode(number.uint32Value) else { return 127 }
        let density = CGFloat(mode.width) / (CGDisplayScreenSize(number.uint32Value).width / 25.4)
        return density.isFinite && (50...600).contains(density) ? density : 127
    }
}

// DeviceKit returns SwiftUI's public ModifiedContent for these modifiers. Opening
// its generic conformance preserves the native value without assuming its layout.
@MainActor
private protocol NativeCanvasModifier {
    func apply(to view: AnyView) -> AnyView
}

extension ModifiedContent: NativeCanvasModifier where Modifier: ViewModifier {
    @MainActor fileprivate func apply(to view: AnyView) -> AnyView { AnyView(view.modifier(modifier)) }
}

@MainActor @Observable
package final class NativeCanvasPresentation {
    var visibleDisplays: [AnyHashable] = []
    package var showsChrome = true
    package var zoom: CGFloat = 1
    /// The magnification of a canvas viewport that places the device's frame, or nil for a composition that is
    /// centered at its natural size.
    package var magnification: CGFloat?
    package var compositionSize = CGSize(width: 500, height: 700)
    /// What the device covers of the composition at a canvas zoom of 1, relative to the composition's center.
    package var viewport: CGRect?
    package var pointScale: CGFloat = 1
    /// The size of the surface that DeviceKit draws its device in, once the surface is found.
    package var surfaceSize: CGSize?
    /// The room around the device that DeviceKit's controls beside the device's buttons take, in the composition's
    /// points. DeviceKit sizes the controls against its rendering surface, so the room is the same at any zoom.
    package var controlMargin: CGFloat = 0
    /// The device's size in a canvas viewport, whose view extends beyond the device for the controls. Elsewhere
    /// the size has the controls' room in it, as large as the room is at a zoom of 1: what presents the canvas
    /// there sizes itself to the natural size.
    package var naturalSize: CGSize {
        guard let viewport else {
            return CGSize(width: compositionSize.width * pointScale, height: compositionSize.height * pointScale)
        }
        let room = magnification == nil ? controlMargin * 2 : 0
        return CGSize(width: (viewport.width + room) * pointScale, height: (viewport.height + room) * pointScale)
    }
    /// How large the device is shown, where 1 is the size that DeviceKit calls physical.
    package var scale: CGFloat { pointScale * zoom * (magnification ?? 1) }
    /// DeviceKit's picture of the device, which the app scales to `scale`.
    package var picture = NativeCanvasPicture()
    /// The zoom at which DeviceKit's picture needs no scaling, between the sizes that DeviceKit can draw for it.
    ///
    /// Outside a canvas viewport the natural size has the controls' room as it is at a zoom of 1. Below 1 the app
    /// therefore reduces what DeviceKit drew at 1, controls and all. Above, the device and its controls must stay
    /// inside the surface.
    package var preferredZoom: CGFloat {
        let zoom = magnification == nil ? max(scale, 1) : scale
        guard let surfaceSize, let viewport else { return zoom }
        let reach = CGSize(width: max(abs(viewport.minX), abs(viewport.maxX)), height: max(abs(viewport.minY), abs(viewport.maxY)))
        guard reach.width > 0, reach.height > 0 else { return zoom }
        return min(zoom, (surfaceSize.width / 2 - controlMargin) / reach.width,
                   (surfaceSize.height / 2 - controlMargin) / reach.height)
    }
    /// How far the view of a composition in a canvas viewport extends beyond the device's frame: the controls' room,
    /// which grows with the picture where the app scales it.
    package var canvasOutset: CGFloat { controlMargin * max(1, scale / preferredZoom) }
    @ObservationIgnored package var onSizeChange: (() -> Void)?
}

/// The zoom of DeviceKit's picture of the device.
///
/// DeviceKit draws its device at the canvas zoom of its environment, and moves to another zoom over about a second,
/// or later: it does not move while its window is hidden. Nothing reports where it is, and nothing stops it. The
/// device's extent in its screen layers shows whether it has arrived once it rests, as long as the device has kept
/// its posture.
package struct NativeCanvasPicture: Equatable {
    /// The canvas zoom that DeviceKit was last asked for.
    package private(set) var askedZoom: CGFloat = 1
    /// The zoom at which the picture last rested.
    package private(set) var zoom: CGFloat = 1
    /// How the picture's way to the zoom that DeviceKit was asked for is told, until it arrives there.
    private var way: Way?

    private enum Way: Equatable {
        /// From the device's extent in the picture where it last rested.
        case from(CGSize)
        /// Not from the device's extent, which no longer compares with the one it had.
        case untold
    }

    package init() {}

    /// Whether DeviceKit has yet to bring the picture to the zoom it was asked for.
    package var isMoving: Bool { way != nil }

    /// Asks DeviceKit for another zoom, from a picture in which the device has an extent. Without one DeviceKit has
    /// drawn no device yet, and draws it at the zoom it finds.
    package mutating func ask(for zoom: CGFloat, from extent: CGSize?) {
        askedZoom = zoom
        guard let extent, extent.width > 0, extent.height > 0 else { return arrived() }
        // A picture that is asked elsewhere on its way still shows how far it is from where it rested.
        if way == nil { way = .from(extent) }
    }

    /// The device has another size at the same zoom, as on a display of another density.
    package mutating func loseExtent() {
        if way != nil { way = .untold }
    }

    /// The picture has kept still at an extent. One whose device grew or shrank evenly to another zoom than
    /// DeviceKit was asked for has stopped on its way, and goes on later. One whose device changed its posture no
    /// longer shows its zoom, and is taken to have arrived.
    package mutating func rested(at extent: CGSize) {
        guard let way else { return }
        if case .from(let start) = way {
            let across = extent.width / start.width, down = extent.height / start.height
            // The parts of the device nearer its viewer grow a little faster than the zoom.
            if abs(across / down - 1) <= 0.02, abs(zoom * across / askedZoom - 1) > 0.05 { return }
        }
        arrived()
    }

    /// The picture is at the zoom that DeviceKit was asked for.
    package mutating func arrived() {
        way = nil
        zoom = askedZoom
    }
}

package struct NativeCanvasRoot: View {
    package let presentation: NativeCanvasPresentation
    package let shown: AnyView
    package let hidden: AnyView
    package let canvasPath: WritableKeyPath<EnvironmentValues, Bool>
    package let zoomPath: WritableKeyPath<EnvironmentValues, CGFloat>
    package var body: some View {
        // AppKit owns the host frame: the root takes exactly the proposed size, even when the measured
        // composition is larger. A magnified presentation keeps the device at the same place from the host's
        // origin, so the host frame changing on every zoom and pan step does not move it within SwiftUI's
        // pixel grid. The host extends beyond the device there, for DeviceKit's controls beside it.
        let magnification = presentation.magnification
        let outset = magnification == nil ? 0 : presentation.canvasOutset
        let viewport = presentation.viewport ?? CGRect(x: -presentation.compositionSize.width / 2,
            y: -presentation.compositionSize.height / 2, width: presentation.compositionSize.width,
            height: presentation.compositionSize.height)
        // DeviceKit moves its picture to the zoom it is asked for by itself. The layout is that of the picture where
        // it will arrive, so that nothing of the app moves against DeviceKit meanwhile.
        let scale = presentation.scale, drawn = presentation.picture.askedZoom
        (presentation.showsChrome ? shown : hidden)
            .environment(canvasPath, false)
            // DeviceKit draws its device at this zoom around the center of its rendering surface, at the display's
            // own resolution. A zoom of 1 is the device's physical size.
            .environment(zoomPath, drawn)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                guard size.width > 0, size.height > 0, size != presentation.compositionSize else { return }
                presentation.compositionSize = size
                presentation.onSizeChange?()
            }
            .offset(x: -viewport.midX * drawn, y: -viewport.midY * drawn)
            .frame(width: viewport.width * drawn, height: viewport.height * drawn)
            // The picture is scaled to the app's scale where DeviceKit cannot draw it.
            .scaleEffect(scale / drawn)
            .frame(width: viewport.width * scale, height: viewport.height * scale)
            .padding(outset)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity,
                   alignment: magnification == nil ? .center : .topLeading)
    }
}
