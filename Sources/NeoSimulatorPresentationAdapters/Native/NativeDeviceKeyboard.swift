import ABIBridge
import AppKit
import Carbon.HIToolbox
import NeoSimulatorDeviceIO
import NeoSimulatorKit
import os

/// Sends keyboard input through guest UniversalHID services carrying each Mac keyboard's
/// properties, preserving layouts such as JIS. Uses CoreDevice for default-set simulators
/// or equivalent guest requests for other sets. SimulatorKit messages assume a US layout.
@MainActor
package final class NativeDeviceKeyboard {
    /// Receives failures of input that was already accepted, such as a keyboard service that could not be created.
    package var onFailure: (any Error) -> Void = { _ in }
    private let transport: any NativeKeyboardTransport
    private let guest: GuestHIDStream?
    /// Mac keyboards by the registry ID of their HID service.
    private var keyboards: [UInt64: any NativeKeyboardService] = [:]
    /// Senders that are not Mac HID services, such as other processes' event sources. Their input counts as synthesized.
    private var unknownSenders: Set<UInt64> = []
    /// The Mac keyboard that last sent input. Synthesized presses, including the modifier synchronization that
    /// `DisplayKeyboardInput` sends, belong to it. Synthesized releases, such as those for lost focus and the end of
    /// Capture Keyboard, may belong to any keyboard, so each keyboard receives them.
    private var activeSender: UInt64?
    /// Carries synthesized input before any Mac keyboard sends input, as Device Hub's main keyboard does.
    private var mainKeyboard: (any NativeKeyboardService)?
    /// Carries the text that the app types. It is a generic keyboard of its own, so the guest reads its keys with the
    /// same layout whatever keyboards the Mac has.
    private var typingKeyboard: (any NativeKeyboardService)?
    /// Keyboards whose guest service could not be removed, which the next removal retries.
    private var unremoved: [any NativeKeyboardService] = []
    private var enabledDisplays: Set<ObjectIdentifier> = []
    private var modifierMonitor: Any?
    private var lastOperation: Task<Void, Never>?
    private var isStopped = false

    /// Connects through a simulator's CoreDevice record, which has said it has HID services. A keyboard's guest service is
    /// created with its first report.
    package static func connect(remote: CoreDeviceRemoteScreenDevice) async throws -> NativeDeviceKeyboard {
        try Task.checkCancellation()
        return NativeDeviceKeyboard(transport: try await CoreDeviceKeyboardTransport(remote: remote))
    }

    /// Connects to the guest's UniversalHID service of a simulator in any device set, which CoreDevice's keyboard
    /// services reach for a default-set simulator. A keyboard's guest service is created with its first report;
    /// connecting sends the guest nothing.
    package static func connect(guest: SimulatorGuestHID) async throws -> NativeDeviceKeyboard {
        let stream = try await GuestHIDStream(guest: guest, feature: CoreDeviceScreenInput.universalHIDFeature)
        return NativeDeviceKeyboard(transport: try await CoreDeviceKeyboardTransport(guest: stream), guest: stream)
    }

    package init(transport: any NativeKeyboardTransport, guest: GuestHIDStream? = nil) {
        self.transport = transport
        self.guest = guest
    }

    isolated deinit {
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
    }

    /// Gives a display the Mac keyboard and observes app-wide modifier changes.
    /// Disabling the last display releases held keys. Modifier releases come separately,
    /// including from `DisplayKeyboardInput` on focus loss.
    package func setEnabled(_ enabled: Bool, for display: AnyObject) {
        let identifier = ObjectIdentifier(display)
        let hadDisplays = !enabledDisplays.isEmpty
        if enabled, !isStopped { enabledDisplays.insert(identifier) } else { enabledDisplays.remove(identifier) }
        if enabledDisplays.isEmpty {
            if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
            modifierMonitor = nil
            if hadDisplays { releaseKeys() }
        } else if modifierMonitor == nil {
            modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                self?.handle(event)
                return event
            }
        }
    }

    package func isEnabled(for display: AnyObject) -> Bool {
        enabledDisplays.contains(ObjectIdentifier(display))
    }

    /// Forwards a key-down, key-up, or modifier change in order. Repeated key-downs are left to the guest's
    /// key repeat, as for a hardware keyboard.
    package func handle(_ event: NSEvent) {
        guard !isStopped, [.keyDown, .keyUp, .flagsChanged].contains(event.type),
              event.type != .keyDown || !event.isARepeat else { return }
        discardFailedGuestServices()
        let targets: [any NativeKeyboardService]
        // A release sent to every keyboard is for whichever one holds the key, so no keyboard presses a key for it.
        var releasesForEveryKeyboard = false
        // A keyboard that starts while no other one remains takes the modifiers the event carries. Otherwise the
        // remaining keyboards hold them, from their own modifier changes or the synchronization for focus.
        var startsAlone = false
        // A Mac keyboard's modifier change carries the modifiers held on every Mac keyboard, and its keyboard takes them.
        // The other keyboards release those the change no longer carries, which the Mac no longer holds.
        var others: [any NativeKeyboardService] = []
        do {
            let sender = try transport.sender(of: event)
            let hadMacKeyboards = !keyboards.isEmpty
            if let macKeyboard = try macKeyboard(sender) {
                activeSender = sender
                if let mainKeyboard {
                    // The Mac keyboard now owns the input. Removing the main keyboard releases what it held.
                    self.mainKeyboard = nil
                    enqueueInput { [weak self] in
                        do { try await mainKeyboard.stop() } catch { self?.unremoved.append(mainKeyboard); self?.onFailure(error) }
                    }
                }
                targets = [macKeyboard]
                startsAlone = !hadMacKeyboards
                if event.type == .flagsChanged { others = allKeyboards.filter { $0 !== macKeyboard } }
            } else if Self.releases(event) {
                // A keyboard that does not hold the key or modifier sends nothing for it.
                targets = allKeyboards
                releasesForEveryKeyboard = true
            } else if let activeSender, let macKeyboard = try macKeyboard(activeSender) {
                targets = [macKeyboard]
                startsAlone = !hadMacKeyboards
            } else {
                startsAlone = mainKeyboard == nil && !hadMacKeyboards
                let keyboard = try mainKeyboard ?? transport.makeMainKeyboard()
                mainKeyboard = keyboard
                targets = [keyboard]
            }
        } catch { onFailure(error); return }
        let heldModifiers = startsAlone ? Self.modifierChange(holding: event) : nil
        for keyboard in targets {
            enqueueInput { [weak self] in
                do {
                    if let heldModifiers { try await keyboard.send(heldModifiers) }
                    // The keyboard's keys are read after its earlier input has been translated.
                    if !releasesForEveryKeyboard, let press = Self.consumedPress(before: event, on: keyboard) {
                        try await keyboard.send(press)
                    }
                    try await keyboard.send(event)
                } catch { self?.onFailure(error) }
            }
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        for keyboard in others {
            enqueueInput { [weak self] in
                // The keyboard's modifiers are read after its earlier input has been translated.
                guard !keyboard.modifierFlags.isSubset(of: flags),
                      let release = Self.modifierChange(to: keyboard.modifierFlags.intersection(flags), at: event) else { return }
                do { try await keyboard.send(release) } catch { self?.onFailure(error) }
            }
        }
    }

    /// Presses and releases `keys` in order on the keyboard that carries the app's typing, after the input accepted
    /// before them. Returns once the keys are sent; the guest acts on them after that. When one cannot be sent, the
    /// keyboard's guest service is removed, which releases what it held, and the failure is thrown.
    package func type(_ keys: [TypedKey]) async throws {
        guard !isStopped else {
            throw RemoteScreenError.unavailable("native-keyboard", "The device's keyboard input has stopped.")
        }
        discardFailedGuestServices()
        // The keyboard is the typing's from now on, so a removal that follows the typing finds it.
        let keyboard = try typingKeyboard ?? transport.makeMainKeyboard()
        typingKeyboard = keyboard
        try await enqueueInput { [weak self] in
            do {
                for key in keys {
                    let flags: NSEvent.ModifierFlags = key.shift ? .shift : []
                    if keyboard.modifierFlags != flags { try await keyboard.send(Self.typedEvent(.flagsChanged, flags)) }
                    try await keyboard.send(Self.typedEvent(.keyDown, flags, keyCode: key.keyCode))
                    try await keyboard.send(Self.typedEvent(.keyUp, flags, keyCode: key.keyCode))
                }
                if !keyboard.modifierFlags.isEmpty { try await keyboard.send(Self.typedEvent(.flagsChanged, [])) }
            } catch {
                if self?.typingKeyboard === keyboard { self?.typingKeyboard = nil }
                do { try await keyboard.stop() } catch { self?.unremoved.append(keyboard) }
                throw error
            }
        }.value
    }

    /// An event of the app's typing. A keyboard's observer takes a key from its key code and the modifiers from
    /// modifier changes, so the event carries no characters.
    private static func typedEvent(
        _ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0
    ) throws -> NSEvent {
        guard
            let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: keyCode)
        else { throw RemoteScreenError.io("native-keyboard", "AppKit made no key event to type with.") }
        return event
    }

    /// Removes every keyboard service so the guest no longer reports a connected hardware keyboard; later input
    /// creates them again with released keys. A service that could not be removed is retried by the next removal.
    package func removeServices() async throws {
        discardFailedGuestServices()
        let detached = allKeyboards + (typingKeyboard.map { [$0] } ?? [])
        keyboards = [:]
        mainKeyboard = nil
        typingKeyboard = nil
        try await enqueue { [weak self] in
            defer { self?.discardFailedGuestServices() }
            // Earlier removals, such as a replaced main keyboard's, have finished, so their failures are retried here.
            let removing = (self?.unremoved ?? []) + detached
            self?.unremoved = []
            var failures: [String] = []
            for keyboard in removing {
                do { try await keyboard.stop() } catch {
                    self?.unremoved.append(keyboard)
                    failures.append(error.localizedDescription)
                }
            }
            if !failures.isEmpty { throw RemoteScreenError.io("native-keyboard-removal", failures.joined(separator: "\n")) }
        }.value
    }

    /// Ends input and removes the services when the device's displays disconnect.
    package func stop() async throws {
        isStopped = true
        enabledDisplays.removeAll()
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
        modifierMonitor = nil
        try await removeServices()
    }

    /// Sends each keyboard a key-up for every key it holds. The guest services remain, so the guest keeps its
    /// hardware keyboards, and the observers translate the key-ups, so later reports no longer carry the keys.
    private func releaseKeys() {
        discardFailedGuestServices()
        for keyboard in allKeyboards {
            enqueueInput { [weak self] in
                // The keyboard's keys are read after its earlier input has been translated.
                for keyCode in keyboard.heldKeyCodes.sorted() {
                    guard let release = Self.keyUp(keyCode) else { continue }
                    do { try await keyboard.send(release) } catch { self?.onFailure(error) }
                }
            }
        }
    }

    private func discardFailedGuestServices() {
        guard guest?.discardFailedConnection() == true else { return }
        keyboards.removeAll()
        mainKeyboard = nil
        typingKeyboard = nil
        unremoved.removeAll()
    }

    @discardableResult
    private func enqueueInput(_ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        let session = guest?.session
        return enqueue { [weak self] in
            defer { self?.discardFailedGuestServices() }
            // The targets were chosen on arrival. An old session's input must not reach its replacement.
            if let failure = session?.failure { throw failure }
            try await operation()
        }
    }

    @discardableResult
    private func enqueue(_ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        let previous = lastOperation
        let task = Task { @MainActor in
            await previous?.value
            try await operation()
        }
        lastOperation = Task { _ = await task.result }
        return task
    }

    private var allKeyboards: [any NativeKeyboardService] {
        keyboards.keys.sorted().compactMap { keyboards[$0] } + (mainKeyboard.map { [$0] } ?? [])
    }

    /// The keyboard of a Mac HID service, or nil for synthesized input and senders that are not Mac HID services.
    private func macKeyboard(_ sender: UInt64) throws -> (any NativeKeyboardService)? {
        guard sender != 0, !unknownSenders.contains(sender) else { return nil }
        if let keyboard = keyboards[sender] { return keyboard }
        guard let keyboard = try transport.makeKeyboard(forSender: sender) else {
            unknownSenders.insert(sender)
            return nil
        }
        keyboards[sender] = keyboard
        return keyboard
    }

    /// Whether `event` releases rather than presses: a key-up, or a modifier change that leaves no modifier held.
    private static func releases(_ event: NSEvent) -> Bool {
        event.type == .keyUp
            || (event.type == .flagsChanged && event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command, .function]))
    }

    /// A modifier change to the modifiers a key event carries. A keyboard's observer reads modifiers only from
    /// modifier changes, so without it the key would reach the guest unmodified.
    private static func modifierChange(holding event: NSEvent) -> NSEvent? {
        // A key event's function flag marks keys such as the arrows rather than a held Fn key.
        let flags = event.modifierFlags.subtracting([.function, .numericPad, .help, .capsLock])
        guard event.type != .flagsChanged, !flags.isDisjoint(with: [.shift, .control, .option, .command]) else { return nil }
        return modifierChange(to: flags, at: event)
    }

    private static func modifierChange(to flags: NSEvent.ModifierFlags, at event: NSEvent) -> NSEvent? {
        NSEvent.keyEvent(with: .flagsChanged, location: event.locationInWindow, modifierFlags: flags,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: 0)
    }

    /// The press of a JIS 英数 or かな key that `event` releases without the keyboard holding it. macOS's input method
    /// takes these keys' key-downs to switch the Mac's input source, so only the key-ups arrive. The guest switches its
    /// input mode on the press, as it does with a JIS hardware keyboard.
    private static func consumedPress(before event: NSEvent, on keyboard: any NativeKeyboardService) -> NSEvent? {
        guard event.type == .keyUp, [UInt16(kVK_JIS_Eisu), UInt16(kVK_JIS_Kana)].contains(event.keyCode),
              !keyboard.heldKeyCodes.contains(event.keyCode) else { return nil }
        return NSEvent.keyEvent(with: .keyDown, location: event.locationInWindow, modifierFlags: event.modifierFlags,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: event.keyCode)
    }

    /// A key-up for a held key. The observer takes the key from the key code alone, not from characters or modifiers.
    private static func keyUp(_ keyCode: UInt16) -> NSEvent? {
        NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode)
    }
}

/// The Mac HID services that send keyboard input and the guest keyboards that receive it.
@MainActor
package protocol NativeKeyboardTransport: AnyObject {
    /// The registry ID of the Mac HID service that produced the event, or 0 for a synthesized event.
    func sender(of event: NSEvent) throws -> UInt64
    /// A guest keyboard described by the Mac HID service `sender`, or nil when no such service exists.
    func makeKeyboard(forSender sender: UInt64) throws -> (any NativeKeyboardService)?
    /// The generic guest keyboard that carries synthesized input before any Mac keyboard sends input.
    func makeMainKeyboard() throws -> any NativeKeyboardService
}

/// One guest keyboard with its own key and modifier state.
@MainActor
package protocol NativeKeyboardService: AnyObject {
    /// The modifiers this keyboard holds: those of the last modifier change it translated.
    var modifierFlags: NSEvent.ModifierFlags { get }
    /// The key codes of the keys this keyboard holds: those it translated a key-down for and no key-up since.
    var heldKeyCodes: Set<UInt16> { get }
    /// Translates the event against this keyboard's state and sends any reports, creating the guest service
    /// with the first of them.
    func send(_ event: NSEvent) async throws
    /// Removes the guest service, which releases what it held.
    func stop() async throws
}

@MainActor
package final class CoreDeviceKeyboardTransport: NativeKeyboardTransport {
    private typealias ServiceFactory = @MainActor (NativeSwiftValue) async throws -> CoreDeviceHIDService
    private let bindings: NativeKeyboardBindings
    /// Binds a keyboard to the session that will create its service.
    private let serviceFactory: @MainActor () -> ServiceFactory

    private init(runtime: ABIRuntime, serviceFactory: @escaping @MainActor () -> ServiceFactory) async throws {
        bindings = try await runtime.prepare { try await NativeKeyboardBindings(runtime: $0) }
        self.serviceFactory = serviceFactory
    }

    package convenience init(remote: CoreDeviceRemoteScreenDevice) async throws {
        try await self.init(runtime: remote.runtime) { { try await CoreDeviceHIDService.connect(remote: remote, descriptor: $0) } }
    }

    fileprivate convenience init(guest: GuestHIDStream) async throws {
        try await self.init(runtime: .shared) { guest.session.createService }
    }

    package func sender(of event: NSEvent) throws -> UInt64 { try bindings.lookup.sender(of: event) }

    package func makeKeyboard(forSender sender: UInt64) throws -> (any NativeKeyboardService)? {
        guard let properties = try bindings.lookup.properties(ofHIDService: sender) else { return nil }
        return try CoreDeviceKeyboardService(createService: serviceFactory(), source: "Mac HID service 0x\(String(sender, radix: 16))",
            descriptor: bindings.descriptor(serviceID: sender, properties: properties), bindings: bindings)
    }

    package func makeMainKeyboard() throws -> any NativeKeyboardService {
        try CoreDeviceKeyboardService(createService: serviceFactory(), source: "synthesized input",
            descriptor: bindings.mainKeyboardDescriptor(), bindings: bindings)
    }
}

@MainActor
private final class CoreDeviceKeyboardService: NativeKeyboardService {
    private static let logger = Logger(subsystem: "dev.lynnswap.NeoSimulator", category: "Keyboard")
    private let createService: @MainActor (NativeSwiftValue) async throws -> CoreDeviceHIDService
    private let source: String
    private let descriptor: NativeSwiftValue
    private let identity: NativeKeyboardBindings.Identity
    private let translator: CoreDeviceEventReports.Translator
    private var service: CoreDeviceHIDService?
    private(set) var modifierFlags: NSEvent.ModifierFlags = []
    private(set) var heldKeyCodes: Set<UInt16> = []

    init(createService: @escaping @MainActor (NativeSwiftValue) async throws -> CoreDeviceHIDService, source: String,
         descriptor: NativeSwiftValue, bindings: NativeKeyboardBindings) throws {
        self.createService = createService
        self.source = source
        self.descriptor = descriptor
        identity = try bindings.identity(of: descriptor)
        translator = try bindings.makeTranslator()
    }

    func send(_ event: NSEvent) async throws {
        let reports = try translator.reports(for: event)
        switch event.type {
        // The observer keeps the modifiers of each modifier change, whatever its key code, and reads none from key events.
        case .flagsChanged: modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        case .keyDown: heldKeyCodes.insert(event.keyCode)
        case .keyUp: heldKeyCodes.remove(event.keyCode)
        default: break
        }
        guard !reports.isEmpty else { return }
        let service: CoreDeviceHIDService
        if let existing = self.service { service = existing } else {
            service = try await createService(descriptor)
            self.service = service
            Self.logger.log("Created the guest keyboard service for \(self.source, privacy: .public): \(self.identity.description, privacy: .public)")
        }
        for report in reports { try service.send(report.value) }
    }

    func stop() async throws { try await service?.stop() }
}

@MainActor
package struct NativeKeyboardBindings {
    /// The layout properties a guest keyboard service carries, as the guest reads them.
    package struct Identity: CustomStringConvertible {
        package let product: String?
        package let standardType: UInt8?
        package let countryCode: UInt8?
        /// Whether the guest counts the service as a hardware keyboard.
        package let isHardwareKeyboard: Bool

        package var description: String {
            "product \(product ?? "unnamed"), StandardType \(standardType.map(String.init) ?? "none"), "
                + "CountryCode \(countryCode.map(String.init) ?? "none"), hardware keyboard \(isHardwareKeyboard)"
        }
    }

    /// The Mac HID services that keyboard input comes from.
    package let lookup: MacHIDServiceLookup
    private let events: CoreDeviceEventReports
    private let markHardwareKeyboard: (NativeSwiftValue) throws -> NativeSwiftValue
    private let makeMainKeyboardDescriptor: () throws -> NativeSwiftValue
    private let identify: (NativeSwiftValue) throws -> Identity

    package init(runtime: ABIRuntime) async throws {
        lookup = try await MacHIDServiceLookup(runtime: runtime)
        events = try await CoreDeviceEventReports(runtime: runtime, eventType: "keyboard")
        // Converting a key press before any service exists proves the translation; without it, keys would vanish.
        guard try !events.makeTranslator().reports(for: CoreDeviceEventReports.sampleKey(.keyDown)).isEmpty else {
            throw RemoteScreenError.unavailable("native-keyboard-report", "UniversalHIDKit did not report a key press.")
        }

        let descriptorType = try await runtime.resolve(.swift(.type("CoreDevice.HIDServiceDescriptor")))
        let descriptorABIs: [NativeSwiftType: NativeType] = [descriptorType: try .opaque(named: descriptorType.name)]
        let receiver = descriptorABIs[descriptorType]
        let setSoftwareKeyboard = try await descriptorType.resolve(.swift(.method("setSoftwareKeyboard(_:)",
            as: ((Bool) -> Bool).self, valueABIs: descriptorABIs, receiverABI: receiver, receiver: .mutating)))
        // Mac input reaches the guest only while its hardware keyboard is connected. Device Hub then marks each
        // descriptor as a hardware keyboard, which turns its generic main keyboard from a software keyboard into one.
        let hardwareKeyboardDescriptor = { (descriptor: NativeSwiftValue) throws -> NativeSwiftValue in
            _ = try unsafe setSoftwareKeyboard.unsafeInvoke(on: descriptor, false)
            return descriptor
        }
        markHardwareKeyboard = hardwareKeyboardDescriptor
        let mainKeyboard = try await descriptorType.resolve(.swift(.staticMethod("mainKeyboard()",
            as: (() -> NativeSwiftValue).self, valueABIs: descriptorABIs)))
        makeMainKeyboardDescriptor = { try hardwareKeyboardDescriptor(unsafe mainKeyboard.unsafeInvoke()) }
        let standardType = try await descriptorType.resolve(.swift(.getter("keyboardStandardType", as: (() -> UInt8?).self,
            valueABIs: descriptorABIs, receiverABI: receiver)))
        let countryCode = try await descriptorType.resolve(.swift(.getter("keyboardCountryCode", as: (() -> UInt8?).self,
            valueABIs: descriptorABIs, receiverABI: receiver)))
        let hardwareKeyboard = try await descriptorType.resolve(.swift(.getter("isBackBoardHardwareKeyboard", as: (() -> Bool).self,
            valueABIs: descriptorABIs, receiverABI: receiver)))
        let product = try await descriptorType.resolve(.swift(.getter("product", as: (() -> String?).self,
            valueABIs: descriptorABIs, receiverABI: receiver)))
        identify = { descriptor in
            Identity(product: try unsafe product.unsafeInvoke(on: descriptor),
                     standardType: try unsafe standardType.unsafeInvoke(on: descriptor),
                     countryCode: try unsafe countryCode.unsafeInvoke(on: descriptor),
                     isHardwareKeyboard: try unsafe hardwareKeyboard.unsafeInvoke(on: descriptor))
        }
    }

    /// An observer with one keyboard's key and modifier state.
    package func makeTranslator() throws -> CoreDeviceEventReports.Translator { try events.makeTranslator() }

    package func descriptor(serviceID: UInt64, properties: [String: Any]) throws -> NativeSwiftValue {
        try markHardwareKeyboard(lookup.descriptor(serviceID: serviceID, properties: properties))
    }

    /// CoreDevice's generic keyboard descriptor, which Device Hub uses for synthesized input.
    package func mainKeyboardDescriptor() throws -> NativeSwiftValue { try makeMainKeyboardDescriptor() }

    package func identity(of descriptor: NativeSwiftValue) throws -> Identity { try identify(descriptor) }
}
