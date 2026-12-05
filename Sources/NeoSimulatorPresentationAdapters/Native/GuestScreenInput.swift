import ABIBridge
import Foundation
import NeoSimulatorDeviceIO

/// Sends integrated-screen touches and buttons through guest HID services.
/// When explicit contact identities are needed, mouse and trackpad touches share the built-in digitizer connection.
@MainActor
package final class GuestScreenInput: NativeScreenInputTransport {
    private let digitizer: GuestHIDStream
    private let contactInput: GuestContactInput?
    private let buttons: GuestButtonInput
    private let codec: GuestHIDCodec
    private var pressed = RemoteScreenPressedInputs()

    package init(guest: SimulatorGuestHID, contactIdentities: Bool = false) async throws {
        if contactIdentities {
            digitizer = try await GuestHIDStream(guest: guest, feature: CoreDeviceHIDService.universalHIDFeature)
            contactInput = try await GuestContactInput(codec: guest.codec)
        } else {
            digitizer = try await GuestHIDStream(guest: guest, feature: CoreDeviceScreenInput.features[.digitizer]!)
            contactInput = nil
        }
        buttons = GuestButtonInput { guest }
        codec = guest.codec
    }

    package func send(_ input: RemoteScreenInput) async throws {
        discardFailedDigitizer()
        defer { discardFailedDigitizer() }
        switch input {
        case .touch(let point, let second, let phase, let edge):
            let connection = try await digitizer.session.connect()
            if let contactInput {
                try await contactInput.send(point: point, second: second, previousSecond: pressed.touch?.1,
                                            phase: phase, edge: edge, on: connection)
            } else {
                try connection.post(.digitizerEvent, codec.digitizerEvent(at: point, second: second, phase: phase, edge: edge))
            }
        case .contacts(let contacts):
            guard let contactInput else {
                throw DeviceIOError.unavailable("guest-contact-input", "This connection has no contact identity input.")
            }
            try await contactInput.send(contacts, on: digitizer.session.connect())
        case .button:
            try await buttons.send(input)
            return
        case .key, .pointer, .pointerButton, .trackpad, .pointerEvent:
            throw DeviceIOError.unavailable("remote-display-input", "The guest's screen input carries only touches and buttons.")
        }
        pressed.record(input)
    }

    /// Releases the touch and then the buttons that the guest holds, and waits until the connections have sent every
    /// message, since releasing a connection discards those it has not sent. What could not be released stays held for
    /// the next stop.
    package func stop() async throws {
        discardFailedDigitizer()
        defer { discardFailedDigitizer() }
        var failures: [String] = []
        if let (point, second, edge) = pressed.touch {
            do { try await send(.touch(point, second, .ended, edge)) } catch { failures.append(error.localizedDescription) }
        }
        if !pressed.contacts.isEmpty {
            let releases = pressed.contacts.sorted { $0.key < $1.key }
                .map { NativeTouchContact(id: $0.key, point: $0.value, isTouching: false) }
            do { try await send(.contacts(releases)) } catch { failures.append(error.localizedDescription) }
        }
        do {
            try await digitizer.session.connection?.flush()
            try await contactInput?.stop()
        } catch { failures.append(error.localizedDescription) }
        do { try await buttons.stop() } catch { failures.append(error.localizedDescription) }
        if !failures.isEmpty { throw DeviceIOError.io("remote-input-release", failures.joined(separator: "\n")) }
    }

    private func discardFailedDigitizer() {
        guard digitizer.discardFailedConnection() else { return }
        contactInput?.activation = nil
        pressed.discard(for: [.digitizer])
    }
}

/// Keeps the built-in digitizer's contact identities, which Indigo's two-point facade cannot express.
@MainActor
private final class GuestContactInput {
    private let codec: GuestHIDCodec
    private let reports: CoreDeviceDigitizerReports
    private let digitizerID: NativeSwiftValue
    private let activationDescriptor: NativeSwiftValue
    var activation: CoreDeviceHIDService?

    init(codec: GuestHIDCodec) async throws {
        self.codec = codec
        reports = try await ABIRuntime.shared.prepare { try await CoreDeviceDigitizerReports(runtime: $0) }
        let idType = try await ABIRuntime.shared.resolve(.swift(.type("CoreDevice.HIDServiceID")))
        digitizerID = try await unsafe idType.resolve(.swift(.staticGetter("mainTouchscreen",
            as: (() -> NativeSwiftValue).self, valueABIs: [idType: try .opaque(named: idType.name)]))).unsafeInvoke()
        activationDescriptor = try await CoreDeviceHIDService.touchscreenGestureDescriptor(runtime: .shared)
    }

    func send(point: CGPoint, second: CGPoint?, previousSecond: CGPoint?, phase: RemoteDeviceTouchPhase, edge: RemoteDeviceTouchEdge,
              on connection: GuestHIDConnection) async throws {
        var contacts = [NativeTouchContact(id: 1, point: point, isTouching: phase != .ended)]
        if let second {
            contacts.append(NativeTouchContact(id: 2, point: second, isTouching: phase != .ended))
        } else if let previousSecond {
            contacts.append(NativeTouchContact(id: 2, point: previousSecond, isTouching: false))
        }
        try await post(reports.make(contacts: contacts, edge: edge), on: connection)
    }

    func send(_ contacts: [NativeTouchContact], on connection: GuestHIDConnection) async throws {
        try await post(reports.make(contacts: contacts), on: connection)
    }

    private func post(_ report: NativeSwiftValue, on connection: GuestHIDConnection) async throws {
        // Creating a service activates the session's built-in digitizer. A newly created touchscreen service is
        // external input on iOS 26 iPhone, so the contact reports must target mainTouchscreen itself.
        if activation == nil { activation = try await connection.createService(activationDescriptor) }
        try connection.post(.request, codec.send(report, to: digitizerID))
    }

    func stop() async throws {
        try await activation?.stop()
        activation = nil
    }
}

/// Sends button usages through the guest's UniversalHID service.
/// Connects on the first press using only the booted guest, without delaying the screen.
/// Reconnects after disconnection without replaying previous input.
@MainActor
package final class GuestButtonInput: NativeScreenInputTransport {
    private let prepare: @MainActor () async throws -> SimulatorGuestHID
    private struct Connection {
        let transport: GuestHIDConnection
        let service: CoreDeviceHIDService
        let reports: CoreDeviceButtonReports
    }
    private var connection: Connection?
    private var pressed = RemoteScreenPressedInputs()

    package init(prepare: @escaping @MainActor () async throws -> SimulatorGuestHID) {
        self.prepare = prepare
    }

    package func send(_ input: RemoteScreenInput) async throws {
        guard case .button(let page, let usage, let state) = input else {
            throw DeviceIOError.unavailable("remote-display-input", "The guest's button input carries only buttons.")
        }
        let connected: Connection
        if let current = connection, !current.transport.hasFailed, !current.service.isRemoved {
            connected = current
        } else {
            let guest = try await prepare()
            let transport = try await guest.connection(to: CoreDeviceHIDService.universalHIDFeature)
            let reports = try await CoreDeviceButtonReports(runtime: .shared)
            let descriptor = try await CoreDeviceHIDService.mainScreenButtonsDescriptor(runtime: .shared)
            connected = Connection(
                transport: transport, service: try await transport.createService(descriptor), reports: reports)
            connection = connected
        }
        try connected.service.send(connected.reports.make(usagePage: page, usage: usage, state: state))
        pressed.record(input)
    }

    /// Releases the buttons that the guest holds, and waits until the connection has sent every message. What could not
    /// be released stays held for the next stop.
    package func stop() async throws {
        var failures: [String] = []
        for button in pressed.buttons.sorted(by: { ($0.page, $0.usage) < ($1.page, $1.usage) }) {
            do { try await send(.button(button.page, button.usage, .up)) } catch { failures.append(error.localizedDescription) }
        }
        do {
            try await connection?.service.stop()
            pressed = RemoteScreenPressedInputs()
        } catch { failures.append(error.localizedDescription) }
        do { try await connection?.transport.flush() } catch { failures.append(error.localizedDescription) }
        if failures.isEmpty { connection = nil }
        if !failures.isEmpty { throw DeviceIOError.io("remote-input-release", failures.joined(separator: "\n")) }
    }
}
