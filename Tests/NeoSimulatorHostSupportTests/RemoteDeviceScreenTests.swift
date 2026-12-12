import ABIBridge
import AppKit
import Carbon
import CoreVideo
import ImageIO
import IOKit
import Metal
@testable import NeoSimulatorDeviceIO
@testable import NeoSimulatorHostSupport
@testable import NeoSimulatorKit
@testable import NeoSimulatorPresentationAdapters
import Synchronization
import Testing
import UniformTypeIdentifiers
import XPC

@MainActor
@Suite
struct RemoteDeviceScreenTests {
    @Test func aQuietScreenGetsAFullKeyframeRecoveryDeadlineAfterLoss() {
        let start = ContinuousClock.now
        var health = RemoteScreenMediaHealth(at: start)
        health.receivedFrame()
        health.receivedPacket(at: start + .seconds(30))
        health.requireKeyframe(at: start + .seconds(30))
        #expect(!health.isTimedOut(at: start + .seconds(30)))
        health.receivedPacket(at: start + .seconds(44))
        health.requireKeyframe(at: start + .seconds(44))
        #expect(!health.isTimedOut(at: start + .seconds(44)))
        #expect(health.isTimedOut(at: start + .seconds(46)))
        health.receivedFrame()
        #expect(!health.isTimedOut(at: start + .seconds(46)))
    }

    @Test func decodedFramesReplaceThePendingHandoffWhileRenderingWaits() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let held = HeldCaptureSession()
        held.release("open", "close")
        defer { held.release("encode") }
        var lifecycle = held.lifecycle
        lifecycle.encoding = { _ in held.block("encode") }
        let layer = CAMetalLayer()
        layer.device = gpu
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        let stream = try RemoteScreenCaptureStream(target: .init(layer: layer), device: gpu, lifecycle: lifecycle)
        var events = stream.events.makeAsyncIterator()
        stream.receiveDecoded(try capturedFrame(width: 4, height: 2, bgra: [0, 0, 0, 255]))
        guard case .frameSize(let size)? = await events.next() else { Issue.record("No frame"); return }
        layer.drawableSize = size
        let rendering = Task { await stream.acceptDrawableSize(size) }
        await held.untilEntered("encode")
        nonisolated(unsafe) let superseded = try capturedFrame(width: 4, height: 2, bgra: [1, 2, 3, 255])
        let originalCount = CFGetRetainCount(superseded)
        stream.receiveDecoded(superseded)
        stream.receiveDecoded(try capturedFrame(width: 4, height: 2, bgra: [4, 5, 6, 255]))
        #expect(CFGetRetainCount(superseded) == originalCount)
        held.release("encode")
        await rendering.value
        let image = try await stream.snapshot()
        let pixels = try #require(image.dataProvider?.data as Data?)
        #expect(Array(pixels.prefix(3)) == [4, 5, 6])
        try await stream.stop()
    }

    @Test func networkVideoDeliversDecodedFramesOnItsCallingExecutor() throws {
        // A black 64 × 32 HEVC frame, including VPS/SPS/PPS and an IDR picture.
        let nals = try [
            "QAEMAf//AWAAAAMAkAAAAwAAAwAelZgJ",
            "QgEBAWAAAAMAkAAAAwAAAwAeoCCCFllZrkyvAWgIAAADAAgAAAMAyEA=",
            "RAHBc9CJ", "KAGvHYDuI4//2IabwA==",
        ].map { try #require(Data(base64Encoded: $0)) }
        let decoder = RemoteScreenHEVCDecoder()
        var size: CGSize?
        decoder.onFrame = { frame in
            #expect(Thread.isMainThread)
            #expect(CVPixelBufferGetIOSurface(frame) != nil)
            size = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        }
        decoder.onFailure = { Issue.record("\($0)") }
        decoder.decode(nals, timestamp: 90_000)
        #expect(size == CGSize(width: 64, height: 32) && !decoder.needsKeyframe)
        decoder.invalidate()
        #expect(decoder.needsKeyframe)
    }

    @Test func networkVideoReassemblesReorderedFragmentsAcrossSequenceWrap() {
        let receiver = RemoteScreenRTPReceiver(source: 7)
        var pictures: [[Data]] = []
        receiver.onAccessUnit = { pictures.append($0.nals) }
        receiver.receive(Self.rtp(sequence: .max, payload: [98, 1, 147, 128, 11]))
        receiver.receive(Self.rtp(sequence: 1, marker: true, payload: [98, 1, 83, 33]))
        #expect(pictures.isEmpty)
        receiver.receive(Self.rtp(sequence: 0, payload: [98, 1, 19, 22]))
        #expect(pictures == [[Data([38, 1, 128, 11, 22, 33])]])
    }

    @Test func networkVideoEndsOnlyForItsSendersByeAndIgnoresLatePictures() {
        let receiver = RemoteScreenRTPReceiver(source: 7)
        var ended = 0
        var pictures = 0
        receiver.onEnd = { ended += 1 }
        receiver.onAccessUnit = { _ in pictures += 1 }
        receiver.receive(Data([129, 203, 0, 1] + RemoteScreenRTPReceiver.word(8)))
        #expect(ended == 0)
        receiver.receive(Data([129, 203, 0, 1] + RemoteScreenRTPReceiver.word(7)))
        receiver.receive(Data([129, 203, 0, 1] + RemoteScreenRTPReceiver.word(7)))
        receiver.receive(Self.rtp(sequence: 1, marker: true, payload: [38, 1, 128]))
        #expect(ended == 1 && pictures == 0)
    }

    @Test func networkVideoDropsLostPicturesAndRequestsAKeyframeFromItsSender() {
        var now: TimeInterval = 0
        let receiver = RemoteScreenRTPReceiver(source: 7, clock: { now })
        var pictures: [[Data]] = []
        var losses = 0
        receiver.onAccessUnit = { pictures.append($0.nals) }
        receiver.onLoss = { losses += 1 }
        receiver.receive(Self.rtp(sequence: 1, payload: [98, 1, 147, 128, 11]))
        receiver.receive(Self.rtp(sequence: 3, marker: true, payload: [98, 1, 83, 33]))
        now = 0.03
        receiver.flushPending()
        #expect(pictures.isEmpty && losses == 1)
        let report = receiver.report(receiver: 9, requestKeyframe: true)
        #expect(Array(report.suffix(12)) == [129, 206, 0, 2, 0, 0, 0, 9, 0, 0, 0, 7])
        receiver.receive(Self.rtp(sequence: 4, timestamp: 2, marker: true, payload: [38, 1, 128, 44]))
        #expect(pictures == [[Data([38, 1, 128, 44])]])
    }

    @Test func networkVideoRejectsTruncatedAggregationAndOtherSources() {
        let receiver = RemoteScreenRTPReceiver(source: 7)
        var pictures: [[Data]] = []
        receiver.onAccessUnit = { pictures.append($0.nals) }
        receiver.receive(Data([128, 228, 0]))
        receiver.receive(Self.rtp(sequence: 1, marker: true, payload: [38, 1, 128], source: 8))
        receiver.receive(Self.rtp(sequence: 1, marker: true, payload: [96, 1, 0, 10, 38, 1]))
        #expect(pictures.isEmpty)
        receiver.receive(Self.rtp(sequence: 2, timestamp: 2, marker: true, payload: [96, 1, 0, 3, 38, 1, 128]))
        #expect(pictures == [[Data([38, 1, 128])]])
    }

    private static func rtp(
        sequence: UInt16, timestamp: UInt32 = 1, marker: Bool = false,
        payload: [UInt8], source: UInt32 = 7
    ) -> Data {
        Data(
            [128, marker ? 228 : 100, UInt8(truncatingIfNeeded: sequence >> 8), UInt8(truncatingIfNeeded: sequence)]
                + RemoteScreenRTPReceiver.word(timestamp) + RemoteScreenRTPReceiver.word(source) + payload)
    }

    @Test func postureCommandsUseIOKitSerializationAndConfirmedAngleThresholds() throws {
        for posture in DevicePosture.allCases {
            let data = try DevicePosturePayload.serialize(posture)
            let value = try data.withUnsafeBytes { bytes in
                let base = try #require(bytes.baseAddress)
                return IOCFUnserializeBinary(base.assumingMemoryBound(to: CChar.self), bytes.count, nil, 0, nil)
            }
            let dictionary = try #require(value as? [String: Any])
            #expect(dictionary["provider"] as? String == "com.apple.Virtualization.VirtualMachines")
            #expect(dictionary["source"] as? String == "hinge-slider-control")
            #expect(dictionary["type"] as? String == "range")
            #expect(dictionary["value"] as? Double == posture.degrees)
        }
        #expect(DevicePosture.confirmed(angle: 0) == .closed)
        #expect(DevicePosture.confirmed(angle: 15) == .partiallyOpen)
        #expect(DevicePosture.confirmed(angle: 175) == .partiallyOpen)
        #expect(DevicePosture.confirmed(angle: 180) == .open)
        #expect(DevicePosture.confirmed(angle: nil) == nil && DevicePosture.confirmed(angle: .nan) == nil)
        #expect(DevicePosturePayload.supports(hardwareModel: "V68AP", features: DevicePosturePayload.features))
        #expect(!DevicePosturePayload.supports(hardwareModel: "v68ap", features: DevicePosturePayload.features.subtracting(["com.apple.coredevice.feature.monitormotion"])))
        #expect(!DevicePosturePayload.supports(hardwareModel: "v99", features: DevicePosturePayload.features))
    }

    @Test func postureSelectionFollowsFeedbackAndPreservesSendFailures() async throws {
        let source = PostureFixtureTransport()
        let id = DeviceInventoryID.coreDevice("command-id-differs-from-udid")
        var receivedID: DeviceInventoryID?
        let model = DevicePostureModel(deviceID: id) { identifier in receivedID = identifier; return source }
        try await model.start()
        await source.waitForObservation()
        #expect(receivedID == id && model.confirmedPosture == nil && model.isSupported)
        await source.emit(0)
        source.holdsSend = true
        let sending = Task { try await model.select(.open) }
        await source.waitForSend()
        #expect(model.confirmedPosture == .closed && !model.canSelect)
        await source.emit(130)
        source.finishSend()
        try await sending.value
        #expect(model.confirmedPosture == .partiallyOpen && model.canSelect)
        await source.emit(180)
        #expect(model.confirmedPosture == .open)
        source.holdsSend = false
        source.sendError = ScreenFixtureError.stream
        await #expect(throws: ScreenFixtureError.self) { try await model.select(.closed) }
        #expect(model.lastError is ScreenFixtureError && model.confirmedPosture == .open && model.canSelect)
        await source.emit(nil)
        #expect(model.confirmedPosture == nil)
        source.updates.finish(throwing: ScreenFixtureError.stream)
        await source.waitForFinish()
        #expect(model.state == .failed && model.lastError is ScreenFixtureError && !model.canSelect)
        await model.stop()
        #expect(source.finished && model.state == .stopped && !model.canSelect)
        source.updates.yield(0)
        #expect(model.confirmedPosture == nil)
    }

    @Test func stoppingPostureControlsDrainsACommandAndItsObservation() async throws {
        let source = PostureFixtureTransport()
        let model = DevicePostureModel(deviceID: .simulator(udid: "simulator-udid", deviceSetPath: nil)) { _ in source }
        try await model.start()
        await source.waitForObservation()
        source.holdsSend = true
        let sending = Task { try await model.select(.open) }
        await source.waitForSend()
        let stopping = Task { await model.stop() }
        await source.waitForFinish()
        source.finishSend()
        await #expect(throws: CancellationError.self) { try await sending.value }
        await stopping.value
        #expect(model.state == .stopped && !model.isSending && source.sent.isEmpty)
    }

    @Test func cancellingPostureStartupDoesNotSubscribeToALateTransport() async throws {
        let source = PostureFixtureTransport()
        let began = AsyncStream<Void>.makeStream()
        var resume: CheckedContinuation<(any DevicePostureTransport)?, Never>?
        let model = DevicePostureModel(deviceID: .coreDevice("command-id")) { _ in
            await withCheckedContinuation { resume = $0; began.continuation.yield(()) }
        }
        let starting = Task { try await model.start() }
        var events = began.stream.makeAsyncIterator()
        await events.next()
        starting.cancel()
        resume?.resume(returning: source)
        await #expect(throws: CancellationError.self) { try await starting.value }
        #expect(model.state == .stopped && !model.canSelect && !source.didBegin)
        await model.stop()
    }

    @Test func retainsCommandIdentityAndReportsPixelsSeparatelyFromAnActiveTransport() async throws {
        let transport = ScreenFixtureTransport()
        let device = try device()
        var receivedID: String?
        let session = RemoteDeviceScreenSession(device: device) { target, _, _ in
            receivedID = target.identifier
            return transport
        }
        var exposedInputWhileConnecting = false
        var observedCapabilities: Set<RemoteDeviceInputKind> = []
        var lostServices: [Set<RemoteDeviceInputKind>] = []
        session.onInputCapabilitiesLost = { lostServices.append($0) }
        session.onStateChange = {
            if session.state == .connecting && session.nativeInputView != nil { exposedInputWhileConnecting = true }
            observedCapabilities = session.inputCapabilities
        }
        try await session.start()
        #expect(exposedInputWhileConnecting)
        #expect(receivedID == "command-identifier")
        #expect(session.deviceID == .coreDevice("command-identifier"))
        #expect(session.state == .connected && !session.hasReceivedFrame)
        #expect(session.canCaptureScreenshot)
        let screenshot = try await session.captureScreenshot()
        #expect(screenshot.width == 1 && screenshot.height == 1)
        transport.inputCapabilities = [.keyboard, .pointer, .digitizer]
        transport.emit(.attributes(RemoteDeviceVideoAttributes(aspectRatio: CGSize(width: 2, height: 1),
            contentsRect: CGRect(x: 0, y: 0, width: 1, height: 1), scaleFactor: 2, orientation: .landscapeRight)))
        #expect(session.videoAttributes?.orientation == .landscapeRight)
        #expect(observedCapabilities == [.keyboard, .pointer, .digitizer])
        transport.inputCapabilities = [.keyboard]
        transport.emit(.inputGeometryChanged)
        #expect(observedCapabilities == [.keyboard] && lostServices.isEmpty)
        transport.emit(.frameReceived)
        #expect(session.hasReceivedFrame)
        try await session.sendKey(4, state: .down)
        #expect(transport.downKeys == [4])
        try await session.releaseInputs()
        #expect(transport.downKeys.isEmpty && !transport.closed && session.state == .connected)
        try await session.sendKey(4, state: .down)
        try await session.stop()
        #expect(transport.downKeys.isEmpty && transport.closed)
        #expect(session.state == .stopped && session.inputCapabilities.isEmpty && !session.canCaptureScreenshot)
        transport.emit(.failure(ScreenFixtureError.stream))
        #expect(session.state == .stopped && session.lastError == nil)
    }

    @Test func nativeCapabilityChangesReachTheSessionAndRetireOnlyTheLostInputService() async throws {
        let source = ScreenCapabilityFixtureSource()
        let transport = ScreenFixtureTransport(capabilitySource: source)
        let session = RemoteDeviceScreenSession(device: try device()) { _, _, _ in transport }
        var visible: Set<RemoteDeviceInputKind> = []
        var lostServices: [Set<RemoteDeviceInputKind>] = []
        session.onInputCapabilitiesLost = { lostServices.append($0) }
        session.onStateChange = { visible = session.inputCapabilities }
        try await session.start()
        #expect(visible.isEmpty)
        await source.change(to: [.keyboard, .digitizer, .pointer, .button])
        #expect(session.nativeInputView != nil && visible == [.keyboard, .digitizer, .pointer, .button])
        try await session.sendKey(4, state: .down)
        try await session.sendButton(usagePage: 12, usage: 48, state: .down)
        #expect(transport.pressed.buttons.count == 1)
        try await session.sendTouch(at: CGPoint(x: 0.5, y: 0.5), phase: .began)
        try await session.sendPointerButton(0, phase: .down, at: CGPoint(x: 0.2, y: 0.3))
        #expect(transport.pressed.touch != nil && transport.pressed.pointerButtons.count == 1)
        await source.change(to: [.keyboard, .pointer])
        #expect(visible == [.keyboard, .pointer] && transport.pressed.touch == nil && transport.pressed.buttons.isEmpty)
        #expect(lostServices == [[.digitizer, .button]])
        #expect(transport.downKeys == [4] && transport.pressed.pointerButtons.count == 1)
        await source.change(to: [.keyboard, .digitizer, .pointer, .button])
        #expect(visible.contains(.digitizer) && visible.contains(.button))
        #expect(transport.pressed.touch == nil && transport.pressed.buttons.isEmpty && lostServices == [[.digitizer, .button]])
        let restored: Set<RemoteDeviceInputKind> = [.keyboard, .digitizer, .pointer, .button]
        await source.change(to: restored)
        #expect(lostServices == [[.digitizer, .button]] && transport.downKeys == [4])
        await source.buffer(snapshots: [[], restored])
        #expect(try source.read() == restored && visible == restored)
        #expect(lostServices == [[.digitizer, .button], restored])
        #expect(transport.downKeys.isEmpty && transport.pressed.pointerButtons.isEmpty)
        try await session.stop()
        #expect(source.finished && transport.downKeys.isEmpty && transport.pressed.pointerButtons.isEmpty)
        let reads = source.reads
        source.lateChange()
        #expect(source.reads == reads && session.state == .stopped && session.inputCapabilities.isEmpty)
    }

    @Test func capabilitySnapshotFailureReachesTheSessionAndStoppingDrainsTheObserver() async throws {
        let source = ScreenCapabilityFixtureSource()
        let transport = ScreenFixtureTransport(capabilitySource: source)
        let session = RemoteDeviceScreenSession(device: try device()) { _, _, _ in transport }
        try await session.start()
        let error: any Error = await withCheckedContinuation { received in
            session.onStateChange = {
                if let error = session.lastError { received.resume(returning: error) }
            }
            source.malformedSnapshot = true
            source.events.yield([.keyboard])
        }
        #expect((error as? DeviceIOError)?.identifier == "remote-input-snapshot" && session.state == .failed)
        session.onStateChange = nil
        try await session.stop()
        #expect(source.finished)
    }

    @Test func cancellationDisconnectsAStartThatCompletesAfterTheWindowStops() async throws {
        let source = ScreenCapabilityFixtureSource()
        let transport = ScreenFixtureTransport(suspendStart: true, capabilitySource: source)
        let session = RemoteDeviceScreenSession(device: try device()) { _, _, _ in transport }
        let start = Task { try await session.start() }
        await transport.waitUntilStarting()
        try await session.stop()
        do { try await start.value; Issue.record("A stopped start completed successfully") }
        catch { #expect(error is CancellationError) }
        #expect(transport.closed && session.state == .stopped && source.finished)
        let reads = source.reads
        source.lateChange()
        #expect(source.reads == reads)
        transport.emit(.connected)
        #expect(session.state == .stopped)
    }

    @Test func callerCancellationAndCleanupFailureRemainVisibleTogether() async throws {
        let transport = ScreenFixtureTransport(suspendStart: true, failCleanup: true)
        let session = RemoteDeviceScreenSession(device: try device()) { _, _, _ in transport }
        let start = Task { try await session.start() }
        await transport.waitUntilStarting()
        start.cancel()
        transport.finishStarting()
        do { try await start.value; Issue.record("Cancellation was lost") }
        catch {
            #expect(error.localizedDescription.contains("fixture cleanup failed"))
            #expect(session.state == .failed)
        }
        transport.failCleanup = false
        try await session.stop()
        #expect(transport.closed && session.state == .stopped)
    }

    @Test func retryClosesTheFailedTransportBeforeOpeningItsReplacement() async throws {
        let old = ScreenFixtureTransport()
        let replacement = ScreenFixtureTransport()
        var attempts = 0
        let session = RemoteDeviceScreenSession(device: try device()) { _, _, _ in
            attempts += 1
            if attempts > 1 { #expect(old.closed) }
            return attempts == 1 ? old : replacement
        }
        try await session.start()
        old.emit(.failure(ScreenFixtureError.stream))
        #expect(session.state == .failed)
        try await session.start()
        #expect(session.state == .connected && session.lastError == nil && old.closed)
        try await session.stop()
        #expect(replacement.closed)
    }

    @Test func frameCaptureDecodesImageIODataAndReleasesWaitersOnFailureOrCancellation() async throws {
        let noDeadline: RemoteScreenFrameCapture.ScheduleTimeout = { _, _ in {} }
        let capture = RemoteScreenFrameCapture(scheduleTimeout: noDeadline)
        let context = try #require(CGContext(data: nil, width: 2, height: 3, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        let image = try await capture.capture { capture.receive(data as Data) }
        #expect(image.width == 2 && image.height == 3)
        do {
            _ = try await capture.capture { capture.receive(Data([0, 1])) }
            Issue.record("Invalid image data was accepted")
        } catch { #expect((error as? RemoteScreenError)?.identifier == "remote-screen-image") }

        let interrupted = RemoteScreenFrameCapture(scheduleTimeout: noDeadline)
        let waiting = Task { try await interrupted.capture { interrupted.fail(ScreenFixtureError.stream) } }
        do { _ = try await waiting.value; Issue.record("The stream failure was lost") }
        catch { #expect(error as? ScreenFixtureError == .stream) }

        let canceled = RemoteScreenFrameCapture(scheduleTimeout: noDeadline)
        var pendingCapture: Task<CGImage, any Error>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            pendingCapture = Task { try await canceled.capture { started.resume() } }
        }
        let task = try #require(pendingCapture)
        task.cancel()
        do { _ = try await task.value; Issue.record("Capture cancellation was lost") }
        catch { #expect(error is CancellationError) }
        let retry = Task.immediate { try await canceled.capture { canceled.receive(data as Data) } }
        canceled.receive(data as Data)
        #expect(try await retry.value.width == 2)
    }

    @Test func aHeldFrameDecodeLeavesTheMainActorFreeAndItsCallerCancellable() async throws {
        let decodes = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let capture = RemoteScreenFrameCapture(scheduleTimeout: { _, _ in {} }, decode: { [decodes, release] _ in
            decodes.continuation.yield()
            var releases = release.stream.makeAsyncIterator()
            _ = await releases.next()
            return image
        })
        var started = decodes.stream.makeAsyncIterator()
        var sends = 0
        let waiting = Task.immediate { try await capture.capture { sends += 1; capture.receive(Data([1])) } }
        #expect(await started.next() != nil)
        // The reply has been taken, so a new request goes out while the decode is held.
        let next = Task.immediate { try await capture.capture { sends += 1; capture.receive(Data([2])) } }
        #expect(await started.next() != nil)
        #expect(sends == 2)
        waiting.cancel()
        do { _ = try await waiting.value; Issue.record("The cancellation was lost") }
        catch { #expect(error is CancellationError) }
        // Finishing both decodes resumes the remaining caller, and the canceled one is not resumed again.
        release.continuation.yield()
        release.continuation.yield()
        #expect(try await next.value.width == 2)
    }

    @Test func startupAndCanceledRepliesDrainBeforeANewCaptureRequestIsSent() async throws {
        let capture = RemoteScreenFrameCapture(scheduleTimeout: { _, _ in {} })
        func png(width: Int) throws -> Data {
            let context = try #require(CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let data = NSMutableData()
            let output = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, try #require(context.makeImage()), nil)
            #expect(CGImageDestinationFinalize(output))
            return data as Data
        }
        var sends: [String] = []
        try await withCheckedThrowingContinuation { (started: CheckedContinuation<Void, any Error>) in
            do {
                try capture.requestInitialFrame { sends.append("startup"); started.resume() }
            } catch { started.resume(throwing: error) }
        }
        let startupReply = try png(width: 1)
        let canceledReply = try png(width: 3)
        var firstSent: CheckedContinuation<Void, Never>?
        let first = Task.immediate { try await capture.capture { sends.append("first"); firstSent?.resume() } }
        #expect(sends == ["startup"])
        await withCheckedContinuation { sent in
            firstSent = sent
            capture.receive(startupReply)
        }
        capture.receive(try png(width: 2))
        #expect(try await first.value.width == 2)

        var canceling: Task<CGImage, any Error>?
        await withCheckedContinuation { (sent: CheckedContinuation<Void, Never>) in
            canceling = Task.immediate { try await capture.capture { sends.append("canceled"); sent.resume() } }
        }
        let canceled = try #require(canceling)
        canceled.cancel()
        do { _ = try await canceled.value; Issue.record("Capture cancellation was lost") }
        catch { #expect(error is CancellationError) }
        var retrySent: CheckedContinuation<Void, Never>?
        let retry = Task.immediate { try await capture.capture { sends.append("retry"); retrySent?.resume() } }
        await withCheckedContinuation { sent in
            retrySent = sent
            capture.receive(canceledReply)
        }
        capture.receive(try png(width: 4))
        #expect(try await retry.value.width == 4)
        #expect(sends == ["startup", "first", "canceled", "retry"])
    }

    @Test func aNativeTimeoutRequiresReconnectBeforeRetryingOnTheSameStream() async throws {
        var deadline: (@MainActor () -> Void)?
        let capture = RemoteScreenFrameCapture(scheduleTimeout: { _, action in
            deadline = action
            return { deadline = nil }
        })
        var sends = 0
        var waiting: Task<CGImage, any Error>?
        await withCheckedContinuation { (sent: CheckedContinuation<Void, Never>) in
            waiting = Task.immediate { try await capture.capture { sends += 1; sent.resume() } }
        }
        let pending = try #require(waiting)
        let expire = try #require(deadline)
        expire()
        do { _ = try await pending.value; Issue.record("A missing frame never timed out") }
        catch { #expect((error as? RemoteScreenError)?.identifier == "remote-screen-capture-timeout") }
        capture.receive(Data())
        do {
            _ = try await capture.capture { sends += 1 }
            Issue.record("A late untagged reply could be reused after a timeout")
        } catch { #expect((error as? RemoteScreenError)?.identifier == "remote-screen-capture-reconnect") }
        #expect(sends == 1)
    }

    @Test func sharedFramebufferConvertsTheDisplayedSurfaceWithoutTreatingVideoCropAsHIDRegion() throws {
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 600))
        let framebuffer = RemoteScreenFramebuffer(frame: container.bounds)
        container.addSubview(framebuffer)
        framebuffer.update(display: .init(size: CGSize(width: 200, height: 400), angle: 90))
        #expect(framebuffer.inputLocations(at: CGPoint(x: 60, y: 420), from: container, clampingToDisplay: false) == nil)
        framebuffer.update(attributes: RemoteDeviceVideoAttributes(aspectRatio: CGSize(width: 800, height: 400),
            contentsRect: CGRect(x: 0.125, y: 0.25, width: 0.5, height: 0.5), scaleFactor: 2, orientation: .landscapeLeft))
        // The landscape display occupies x=0...600, y=150...450. AppKit's container is not flipped.
        let topLeft = try #require(framebuffer.inputLocations(at: CGPoint(x: 60, y: 420), from: container,
                                                             clampingToDisplay: false))
        #expect(abs(topLeft.touch.x - 0.1) < 0.0001)
        #expect(abs(topLeft.touch.y - 0.9) < 0.0001)
        #expect(abs(topLeft.pointer.x - 0.1) < 0.0001)
        #expect(abs(topLeft.pointer.y - 0.1) < 0.0001)
        // UniversalHIDKit places the pointer of a mouse movement by mapping its location with the transform, as the
        // display's pointer input places it.
        func expectPointerTransform(of locations: RemoteDeviceInputLocations, _ pointers: [(CGPoint, CGPoint)]) {
            for (point, pointer) in pointers {
                let mapped = point.applying(locations.pointerTransform)
                #expect(abs(mapped.x - pointer.x) < 0.0001 && abs(mapped.y - pointer.y) < 0.0001, "\(point): \(mapped)")
            }
        }
        expectPointerTransform(of: topLeft, [(CGPoint(x: 60, y: 420), CGPoint(x: 0.1, y: 0.1)),
                                             (CGPoint(x: 60, y: 180), CGPoint(x: 0.1, y: 0.9)),
                                             (CGPoint(x: 540, y: 180), CGPoint(x: 0.9, y: 0.9))])
        #expect(framebuffer.inputLocations(at: CGPoint(x: 300, y: 550), from: container, clampingToDisplay: false) == nil)
        let release = try #require(framebuffer.inputLocations(at: CGPoint(x: 300, y: 550), from: container,
                                                             clampingToDisplay: true))
        #expect(abs(release.pointer.y) < 0.0001)
        framebuffer.update(display: .init(size: CGSize(width: 200, height: 400), angle: 0))
        let portrait = try #require(framebuffer.inputLocations(at: CGPoint(x: 180, y: 540), from: container,
                                                              clampingToDisplay: false))
        #expect(abs(portrait.touch.x - 0.1) < 0.0001)
        #expect(abs(portrait.touch.y - 0.1) < 0.0001)
        #expect(portrait.pointer == portrait.touch)
        // The portrait display occupies x=150...450, y=0...600.
        expectPointerTransform(of: portrait, [(CGPoint(x: 180, y: 540), CGPoint(x: 0.1, y: 0.1)),
                                              (CGPoint(x: 420, y: 60), CGPoint(x: 0.9, y: 0.9))])
        framebuffer.update(display: nil)
        #expect(framebuffer.inputLocations(at: CGPoint(x: 300, y: 300), from: container, clampingToDisplay: true) == nil)
    }

    @Test func capturedFramesInTheInterfaceOrientationStayUprightOnTheRotatedDisplay() throws {
        // The rotated 200×400 display fills 600×300 of the container, or 300×600 upside down.
        let cases: [(angle: CGFloat, frame: CGSize, topLeft: CGPoint)] = [
            (90, CGSize(width: 800, height: 400), CGPoint(x: 0, y: 450)),
            (270, CGSize(width: 800, height: 400), CGPoint(x: 0, y: 450)),
            (180, CGSize(width: 400, height: 800), CGPoint(x: 150, y: 600)),
        ]
        for (angle, frame, topLeft) in cases {
            let container = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 600))
            let video = CALayer()
            let framebuffer = RemoteScreenFramebuffer(frame: container.bounds, video: video)
            container.addSubview(framebuffer)
            let display = RemoteScreenFramebuffer.Display(size: CGSize(width: 200, height: 400), angle: angle)
            framebuffer.update(display: display)
            framebuffer.update(attributes: CoreDeviceCaptureTransport.videoAttributes(frame: frame, display: display))
            let corner = try #require(framebuffer.layer).convert(CGPoint(x: 0, y: frame.height), from: video)
            #expect(abs(corner.x - topLeft.x) < 0.001 && abs(corner.y - topLeft.y) < 0.001, "Angle \(angle): \(corner)")
        }
        // A frame still in the display's native shape is not counter-rotated during a quarter turn.
        let turning = RemoteScreenFramebuffer.Display(size: CGSize(width: 200, height: 400), angle: 90)
        #expect(CoreDeviceCaptureTransport.videoAttributes(frame: CGSize(width: 400, height: 800), display: turning).orientation == .portrait)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: RemoteDeviceChromeResources.deviceKitDirectory.appendingPathComponent("chrome_map.plist").path),
                   "Requires DeviceKit's installed device chrome"))
    func theDeviceFrameSurroundsAnUnavailableScreenAndKeepsItsInputAlignedWhenTurned() async throws {
        try await CoreDeviceDisplayGeometry.loadRuntime()
        // An iPhone Air reports the chrome that DeviceKit's map also gives its product type.
        let reported = RemoteDeviceDisplay(pixelSize: CGSize(width: 1260, height: 2736), scale: 3,
            chromeIdentifier: "com.apple.dt.devicekit.chrome.phone12", maskIdentifier: "1506CF9E-8F5F-48D9-91CA-E852368519A5")
        let unreported = RemoteDeviceDisplay(pixelSize: reported.pixelSize, scale: reported.scale, chromeIdentifier: nil, maskIdentifier: nil)
        let resources = try #require(try RemoteDeviceChromeResources(display: reported, productType: nil))
        #expect(try RemoteDeviceChromeResources(display: unreported, productType: "iPhone18,4") == resources)
        // Its side button sends the same consumer usage as the screen's Lock control.
        #expect(resources.mask != nil && resources.buttons["power"] == RemoteDeviceChromeButton(usagePage: 0x0c, usage: 0x30))
        let session = RemoteDeviceScreenSession(device: try device(), readDisplay: { _ in reported }) { _, _, _ in
            throw RemoteScreenCaptureSourceError(reason: .disconnected)
        }
        let frame = try #require(session.contentView as? RemoteDeviceFrameView)
        frame.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        await #expect(throws: RemoteScreenCaptureSourceError.self) { try await session.start() }
        await wait(session) { frame.chrome != nil }
        // Apps dropped on the frame reach the presentation that installs them.
        #expect(frame.chrome?.view.registeredDraggedTypes.isEmpty == true)
        let framebuffer = RemoteScreenFramebuffer(frame: frame.screen.bounds)
        framebuffer.autoresizingMask = [.width, .height]
        frame.screen.addSubview(framebuffer)
        for angle: CGFloat in [0, 90] {
            frame.angle = angle
            frame.layoutSubtreeIfNeeded()
            let display = RemoteScreenFramebuffer.Display(size: CGSize(width: 420, height: 912), angle: angle)
            framebuffer.update(display: display)
            framebuffer.update(attributes: CoreDeviceCaptureTransport.videoAttributes(
                frame: angle == 0 ? CGSize(width: 1260, height: 2736) : CGSize(width: 2736, height: 1260), display: display))
            let screen = frame.screen.convert(frame.screen.bounds, to: frame)
            #expect(frame.chrome?.view.isHidden == false && frame.screen.layer?.mask != nil)
            #expect(abs(screen.width / screen.height - (angle == 0 ? 1260.0 / 2736 : 2736.0 / 1260)) < 0.001)
            #expect(frame.bounds.insetBy(dx: 8, dy: 8).contains(screen), "Angle \(angle): \(screen) has no bezel in \(frame.bounds)")
            // The display's top-left corner is wherever the device frame turned it, and the frame itself takes no touches.
            // Input reaches within a quarter point of the display's edges, which fall between backing pixels.
            let corner = angle == 0 ? CGPoint(x: screen.minX + 0.25, y: screen.maxY - 0.25)
                : CGPoint(x: screen.maxX - 0.25, y: screen.maxY - 0.25)
            let origin = try #require(framebuffer.inputLocations(at: corner, from: frame, clampingToDisplay: false))
            #expect(origin.touch.x < 0.01 && origin.touch.y < 0.01, "Angle \(angle): \(origin.touch)")
            #expect(framebuffer.inputLocations(at: CGPoint(x: screen.minX - 2, y: screen.midY), from: frame, clampingToDisplay: false) == nil)
        }
        try await session.stop()
    }

    @Test(
        .enabled(
            if: FileManager.default.fileExists(
                atPath: RemoteDeviceChromeResources.deviceKitDirectory.appendingPathComponent("chrome_map.plist").path),
            "Requires DeviceKit's installed device chrome"), arguments: [false, true])
    func aScreenConnectionRechecksFrameMetadataWhenItBecomesReady(finishesAfterConnection: Bool) async throws {
        try await CoreDeviceDisplayGeometry.loadRuntime()
        let reported = RemoteDeviceDisplay(
            pixelSize: CGSize(width: 1260, height: 2736), scale: 3,
            chromeIdentifier: "com.apple.dt.devicekit.chrome.phone12",
            maskIdentifier: "1506CF9E-8F5F-48D9-91CA-E852368519A5")
        let initialRead = ScreenFixtureGate()
        let finishInitialRead = ScreenFixtureGate()
        let frameReady = ScreenFixtureGate()
        let transport = ScreenFixtureTransport(suspendStart: true)
        var reads = 0
        let displayReady = Mutex(false)
        let session = RemoteDeviceScreenSession(
            device: try device(),
            readDisplay: { _ in
                reads += 1
                if reads == 1 {
                    initialRead.signal()
                    if finishesAfterConnection { await finishInitialRead.hold() }
                    return nil
                }
                return displayReady.withLock { $0 } ? reported : nil
            }
        ) { _, _, _ in transport }
        let frame = try #require(session.contentView as? RemoteDeviceFrameView)
        frame.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        session.onStateChange = { if frame.chrome != nil { frameReady.signal() } }
        let start = Task { try await session.start() }
        try await initialRead.wait(timeout: .seconds(5))
        await transport.waitUntilStarting()
        displayReady.withLock { $0 = true }
        transport.finishStarting()
        try await start.value
        if finishesAfterConnection { finishInitialRead.resume() }
        try await frameReady.wait(timeout: .seconds(5))
        frame.layoutSubtreeIfNeeded()
        #expect(frame.chrome?.view.isHidden == false && frame.screen.layer?.mask != nil)
        try await session.stop()
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: RemoteDeviceChromeResources.deviceKitDirectory.appendingPathComponent("chrome_map.plist").path),
                   "Requires DeviceKit's installed device chrome"))
    func physicalRotationAnimatesTheBezelAndVideoAsOnePresentation() async throws {
        try await CoreDeviceDisplayGeometry.loadRuntime()
        let reported = RemoteDeviceDisplay(pixelSize: CGSize(width: 1260, height: 2736), scale: 3,
            chromeIdentifier: "com.apple.dt.devicekit.chrome.phone12", maskIdentifier: "1506CF9E-8F5F-48D9-91CA-E852368519A5")
        let transport = ScreenFixtureTransport()
        let session = RemoteDeviceScreenSession(device: try device(), readDisplay: { _ in reported }) { _, _, _ in transport }
        let frame = try #require(session.contentView as? RemoteDeviceFrameView)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = frame
        window.orderBack(nil)
        defer { window.close() }
        try await session.start()
        await wait(session) { frame.chrome != nil }
        frame.layoutSubtreeIfNeeded()
        transport.emit(.displayAngle(90))
        #expect(session.state == .connected && frame.angle == 90)
        #expect(frame.chrome?.view.superview === frame.screen.superview)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let host = try #require(frame.screen.superview?.superview)
            let animation = try #require(host.layer?.animation(forKey: "displayRotation") as? CAKeyframeAnimation)
            let values = try #require(animation.values as? [NSValue])
            #expect(animation.duration > 0 && values.count > 2)
            let first = CATransform3DGetAffineTransform(try #require(values.first).caTransform3DValue)
            #expect(atan2(first.b, first.a) > 0, "The clockwise device turn must start at the previous portrait angle.")
            #expect(CATransform3DIsIdentity(try #require(values.last).caTransform3DValue))
            // Freeze an intermediate displayed angle; input must follow those pixels rather than the final frame.
            let held = try #require(animation.copy() as? CAKeyframeAnimation)
            held.speed = 0
            held.timeOffset = held.duration / 2
            host.layer?.add(held, forKey: "displayRotation")
            window.displayIfNeeded()
            CATransaction.flush()
            await wait(session) { abs(host.layer?.presentation()?.affineTransform().b ?? 0) > 0.1 }
            let shown = try #require(host.layer?.presentation())
            let parent = try #require(host.superview)
            let modelPoint = frame.screen.convert(CGPoint(x: frame.screen.bounds.width * 0.25,
                                                          y: frame.screen.bounds.height * 0.75), to: nil)
            let local = host.convertToLayer(host.convert(modelPoint, from: nil))
            let displayed = parent.convert(parent.convertFromLayer(shown.convert(local, to: shown.superlayer)), to: nil)
            let container = try #require(frame.superview)
            #expect(frame.hitTest(container.convert(displayed, from: nil)) == nil)
            let mapping = CGAffineTransform(scaleX: 1 / 600, y: 1 / 800)
            transport.pointerTransform = mapping
            let expected = modelPoint.applying(mapping)
            let locations = try #require(session.inputLocations(atWindowPoint: displayed))
            let pointer = displayed.applying(locations.pointerTransform)
            #expect(abs(locations.touch.x - expected.x) < 0.001 && abs(locations.touch.y - expected.y) < 0.001)
            #expect(abs(pointer.x - expected.x) < 0.001 && abs(pointer.y - expected.y) < 0.001)
        }
        try await session.stop()
    }

    @Test func captureStreamCapturesItsCurrentIOSurfaceFrameAndDropsFramesAfterStopping() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let layer = CAMetalLayer()
        layer.device = gpu
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        let stream = try RemoteScreenCaptureStream(target: .init(layer: layer), device: gpu)
        var events = stream.events.makeAsyncIterator()
        await #expect(throws: RemoteScreenError.self) { try await stream.snapshot() }
        stream.receiveDecoded(try capturedFrame(width: 4, height: 2, bgra: [0x10, 0x20, 0x30, 0xFF]))
        guard case .frameSize(let size)? = await events.next() else { Issue.record("The first frame was not reported"); return }
        #expect(size == CGSize(width: 4, height: 2))
        layer.drawableSize = size
        await stream.acceptDrawableSize(size)
        await stream.receive(try capturedFrame(width: 4, height: 2, bgra: [0x40, 0x50, 0x60, 0xFF]))
        let image = try await stream.snapshot()
        let pixels = try #require(image.dataProvider?.data as Data?)
        #expect(image.width == 4 && image.height == 2 && Array(pixels.prefix(3)) == [0x40, 0x50, 0x60])
        try await stream.stop()
        await stream.receive(try capturedFrame(width: 8, height: 2, bgra: [0, 0, 0, 0xFF]))
        await #expect(throws: RemoteScreenError.self) { try await stream.snapshot() }
        // A failure, or the late frame's new size, would be an event before the stream ended.
        #expect(await events.next() == nil)

        let copying = try RemoteScreenCaptureStream(target: .init(layer: CAMetalLayer()), device: gpu)
        var failures = copying.events.makeAsyncIterator()
        await copying.receive(try capturedFrame(width: 4, height: 2, bgra: [0, 0, 0, 0xFF], ioSurface: false))
        guard case .failure(let error)? = await failures.next() else { Issue.record("A CPU-only frame was accepted"); return }
        #expect((error as? RemoteScreenError)?.identifier == "remote-screen-frame-surface")
        await #expect(throws: RemoteScreenError.self) { try await copying.snapshot() }
        try await copying.stop()
    }

    @Test func deviceKitsPluginFindsADisplaysLayerByTheRegistrysObjectiveCNames() throws {
        let device = UUID()
        // The plugin shares no Swift module with the app, and looks the registry up as this does.
        typealias MakeLayer = @convention(c) (AnyClass, Selector, NSUUID, UInt32) -> Unmanaged<CALayer>?
        typealias Offers = @convention(c) (AnyClass, Selector, NSUUID) -> ObjCBool
        let registry: AnyClass = try #require(NSClassFromString("NeoSimulatorDeviceKitDisplayLayers"))
        let makeSelector = NSSelectorFromString("makeLayerForDevice:display:")
        let offersSelector = NSSelectorFromString("offersDevice:")
        let makeLayer = unsafeBitCast(
            method_getImplementation(try #require(class_getClassMethod(registry, makeSelector))), to: MakeLayer.self)
        let offers = unsafeBitCast(
            method_getImplementation(try #require(class_getClassMethod(registry, offersSelector))), to: Offers.self)
        #expect(!offers(registry, offersSelector, device as NSUUID).boolValue)
        #expect(makeLayer(registry, makeSelector, device as NSUUID, 2) == nil)

        // Two screens show the device, and each view of a display holds its own layer of the same frame.
        DeviceKitDisplayLayers.offer(device)
        DeviceKitDisplayLayers.offer(device)
        let first = try #require(makeLayer(registry, makeSelector, device as NSUUID, 2)?.takeUnretainedValue())
        let frame = try capturedFrame(width: 4, height: 8, bgra: [], bgraAt: { _, _ in [0, 0, 0, 255] })
        DeviceKitDisplayLayers.show(frame, visible: CGSize(width: 2, height: 6), on: 2, of: device)
        let second = try #require(makeLayer(registry, makeSelector, device as NSUUID, 2)?.takeUnretainedValue())
        #expect(first !== second && first.contents != nil && second.contents != nil)
        // The frame's padding is at its right and bottom, and a layer's unit space starts at its bottom left.
        #expect(first.contentsRect == CGRect(x: 0, y: 0.25, width: 0.5, height: 0.75))
        #expect(second.contentsRect == first.contentsRect)
        DeviceKitDisplayLayers.withdraw(device)
        #expect(offers(registry, offersSelector, device as NSUUID).boolValue)
        DeviceKitDisplayLayers.withdraw(device)
        #expect(!offers(registry, offersSelector, device as NSUUID).boolValue)
    }

    @Test func aFoldingDevicesActiveDisplayIsShownInsteadOfItsPrimaryDisplay() {
        typealias State = CoreDeviceDisplayGeometry.DisplayState
        let cover = State(identifier: 1, isBuiltIn: true, isActive: false, isExternal: false, isPrimary: true)
        let inner = State(identifier: 2, isBuiltIn: true, isActive: true, isExternal: false, isPrimary: false)
        // CoreDevice also lists the display that its screen stream draws into.
        let stream = State(identifier: 4, isBuiltIn: false, isActive: false, isExternal: false, isPrimary: false)
        #expect(State.shownIndex(among: [cover, inner, stream]) == 1)
        #expect(State.shownIndex(among: [cover, stream]) == 0)
        let monitor = State(identifier: 3, isBuiltIn: false, isActive: true, isExternal: true, isPrimary: false)
        let only = State(identifier: 1, isBuiltIn: true, isActive: nil, isExternal: false, isPrimary: true)
        #expect(State.shownIndex(among: [only, monitor]) == 0)
        #expect(State.shownIndex(among: [stream]) == nil)

        // The device's video changes to its cover display while the device still reports the inner one as active.
        #expect(State.shownIndex(among: [cover, inner, stream], carrying: 1) == 0)
        #expect(State.shownIndex(among: [cover, inner, stream], carrying: 4) == 1)
        // An iPhone Duo's video carries its cover display unscaled, and its inner display scaled to the width of
        // the cover display's raster. Each arrives padded to the encoder's blocks.
        let panels = [
            RemoteScreenBuiltInDisplay(identifier: 1, pixelSize: CGSize(width: 1398, height: 2034)),
            RemoteScreenBuiltInDisplay(identifier: 2, pixelSize: CGSize(width: 2007, height: 2853)),
        ]
        let carried = { RemoteScreenCaptureStream.carriedDisplay(in: $0, among: panels)?.identifier }
        #expect(carried(CGSize(width: 1408, height: 2048)) == 1)
        #expect(carried(CGSize(width: 1408, height: 2016)) == 2)
        #expect(carried(CGSize(width: 2016, height: 1408)) == 2)
        #expect(carried(CGSize(width: 1280, height: 720)) == nil)
        // Two displays of one size fill the same frame.
        #expect(RemoteScreenCaptureStream.carriedDisplay(
            in: CGSize(width: 1408, height: 2048), among: [panels[0], panels[0]]) == nil)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: RemoteDeviceChromeResources.deviceKitDirectory.appendingPathComponent("chrome_map.plist").path),
                   "Requires DeviceKit's installed device chrome"))
    func theDeviceFrameFollowsTheDisplayThatAFoldingDeviceShows() async throws {
        try await CoreDeviceDisplayGeometry.loadRuntime()
        // An iPhone Duo's cover and inner displays, as DeviceKit sizes and identifies them.
        let cover = RemoteDeviceDisplay(pixelSize: CGSize(width: 1398, height: 2034), scale: 3,
            chromeIdentifier: "com.apple.dt.devicekit.chrome.phone15", maskIdentifier: "1C896A2B-F0D7-405C-8D0F-66E4B80AD044")
        let inner = RemoteDeviceDisplay(pixelSize: CGSize(width: 2007, height: 2853), scale: 3,
            chromeIdentifier: "com.apple.dt.devicekit.chrome.phone14", maskIdentifier: "BF0DC480-5EE2-4EC1-B02B-C75E94759832")
        var reads = 0
        let transport = ScreenFixtureTransport()
        let session = RemoteDeviceScreenSession(device: try device(), readDisplay: { _ in reads += 1; return cover }) {
            _, _, _ in transport
        }
        let frame = try #require(session.contentView as? RemoteDeviceFrameView)
        frame.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        try await session.start()
        await wait(session) { frame.display == cover }
        let closed = try #require(frame.chrome)
        // The transport's reports name the display, so the device is not asked again.
        let settled = reads
        transport.emit(.displayShown(cover))
        transport.emit(.displayShown(inner))
        // The inner display's orientation does not turn the cover display's frame; its own frame is shown at it.
        transport.emit(.displayAngle(90))
        #expect(frame.display == cover && frame.angle == 0)
        await wait(session) { frame.display == inner }
        #expect(frame.chrome !== closed && closed.view.superview == nil && frame.angle == 90)
        // A display without installed chrome does not stay inside another display's chrome, on a return to it either.
        let bare = RemoteDeviceDisplay(
            pixelSize: inner.pixelSize, scale: inner.scale, chromeIdentifier: nil, maskIdentifier: nil)
        for _ in 0..<2 {
            transport.emit(.displayShown(inner))
            await wait(session) { frame.display == inner }
            transport.emit(.displayShown(bare))
            await wait(session) { frame.chrome == nil }
        }
        #expect(frame.display == nil && reads == settled)
        try await session.stop()

        // A transport that draws the whole device, as DeviceKit's device view does, gets no frame around it.
        let drawing = ScreenFixtureTransport()
        drawing.drawsDevice = true
        let drawn = RemoteDeviceScreenSession(device: try device(), readDisplay: { _ in cover }) { _, _, _ in drawing }
        let unframed = try #require(drawn.contentView as? RemoteDeviceFrameView)
        unframed.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        try await drawn.start()
        #expect(unframed.chrome == nil)
        drawing.emit(.displayShown(inner))
        #expect(unframed.chrome == nil && unframed.display == nil)
        try await drawn.stop()
    }

    /// DeviceKit's views take every key equivalent for the device, so the container of its device view runs the
    /// app's enabled command for a key first.
    @Test func theDeviceViewRunsTheAppsEnabledCommandsBeforeTheDevicesKeys() throws {
        _ = NSApplication.shared
        final class DeviceKeys: NSView {
            var equivalents: [String] = []
            override func performKeyEquivalent(with event: NSEvent) -> Bool {
                equivalents.append(event.charactersIgnoringModifiers ?? "")
                return true
            }
        }
        final class Command: NSObject, NSMenuItemValidation {
            var runs = 0
            var isEnabled = true
            @objc func run(_ sender: Any?) { runs += 1 }
            func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { isEnabled }
        }
        let command = Command()
        let menu = NSMenu()
        menu.addItem(withTitle: "Save Screen", action: #selector(Command.run(_:)), keyEquivalent: "s").target = command
        let container = DeviceViewFittingView()
        container.commandMenu = { menu }
        let device = DeviceKeys()
        container.addSubview(device)
        menu.addItem(withTitle: "Help", action: #selector(Command.run(_:)), keyEquivalent: "?").target = command
        func press(_ key: String, _ flags: NSEvent.ModifierFlags = .command) throws -> Bool {
            container.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)))
        }
        #expect(try press("s") && command.runs == 1 && device.equivalents.isEmpty)
        #expect(try press("j") && device.equivalents == ["j"])
        // Shift types the character of a command whose own modifiers leave Shift out.
        #expect(try press("?", [.command, .shift]) && command.runs == 2 && device.equivalents == ["j"])
        let arrow = menu.addItem(withTitle: "Previous", action: #selector(Command.run(_:)), keyEquivalent: "\u{f702}")
        arrow.target = command
        arrow.keyEquivalentModifierMask = [.command, .shift]
        let left = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                timestamp: 1, windowNumber: 0, context: nil, characters: "\u{f702}",
                charactersIgnoringModifiers: "\u{f702}",
                isARepeat: false, keyCode: 123))
        #expect(container.performKeyEquivalent(with: left) && command.runs == 3)
        // The menu alone would consume a disabled command's key.
        command.isEnabled = false
        #expect(try press("s") && command.runs == 3 && device.equivalents == ["j", "s"])
    }

    @Test func primaryDisplayFramesExcludeEncodingPaddingBeforeAndAfterRotation() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let layer = CAMetalLayer()
        layer.device = gpu
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        let stream = try RemoteScreenCaptureStream(target: .init(layer: layer), device: gpu)
        var events = stream.events.makeAsyncIterator()
        let cases: [(display: CGSize, encoded: CGSize, visible: CGSize)] = [
            (CGSize(width: 3, height: 5), CGSize(width: 4, height: 8), CGSize(width: 3, height: 5)),
            (CGSize(width: 3, height: 5), CGSize(width: 8, height: 4), CGSize(width: 5, height: 3)),
            // A folding device's inner display arrives scaled down to the raster of its smaller primary display.
            (CGSize(width: 6, height: 10), CGSize(width: 4, height: 8), CGSize(width: 4, height: 7)),
        ]
        for (display, encoded, visible) in cases {
            let buffer = try capturedFrame(
                width: Int(encoded.width), height: Int(encoded.height), bgra: [],
                bgraAt: { x, y in [UInt8(x), UInt8(y), 80, 255] })
            stream.receiveDecoded(buffer, displaySize: display)
            guard case .frameSize(let size)? = await events.next() else {
                Issue.record("No visible frame size"); return
            }
            #expect(size == visible)
            layer.drawableSize = size
            await stream.acceptDrawableSize(size)
            let image = try await stream.snapshot()
            #expect(CGSize(width: image.width, height: image.height) == visible)
            let pixels = try #require(image.dataProvider?.data as Data?)
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let offset = y * image.bytesPerRow + x * 4
                    #expect(Array(pixels[offset..<(offset + 3)]) == [UInt8(x), UInt8(y), 80])
                }
            }
        }
        try await stream.stop()
    }

    @Test func aCaptureStreamAnswersAndAcceptsStopWhileItsSessionCallsAreHeld() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let session = HeldCaptureSession()
        let stream = try RemoteScreenCaptureStream(target: .init(layer: CAMetalLayer()), device: gpu, lifecycle: session.lifecycle)
        var events = stream.events.makeAsyncIterator()
        let start = Task { try await stream.start(sourceID: "fixture") }
        await session.untilEntered("open")
        // The session call blocks its own queue; frames, sizes and captures are answered meanwhile.
        await stream.receive(try capturedFrame(width: 4, height: 2, bgra: [0x10, 0x20, 0x30, 0xFF]))
        guard case .frameSize? = await events.next() else { Issue.record("The first frame was not reported"); return }
        await stream.acceptDrawableSize(CGSize(width: 8, height: 8))
        let image = try await stream.snapshot()
        #expect(image.width == 4)

        // Stopping is accepted at once and ends the start's wait, but nothing runs ahead of the held call.
        let stop = Task { try await stream.stop() }
        do { try await start.value; Issue.record("The stop did not end the start") }
        catch { #expect(error is CancellationError) }
        #expect(await events.next() == nil)
        await #expect(throws: RemoteScreenError.self) { try await stream.snapshot() }
        #expect(session.entered == ["open"])
        session.release("open")
        await session.untilEntered("close")
        #expect(session.entered == ["open", "close"])
        session.release("close")
        try await stop.value
        try await stream.stop()
        #expect(session.entered == ["open", "close"])
    }

    @Test func cancellingACaptureStreamStartLeavesItsSessionForTheStopThatFollows() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let session = HeldCaptureSession()
        let stream = try RemoteScreenCaptureStream(target: .init(layer: CAMetalLayer()), device: gpu, lifecycle: session.lifecycle)
        let start = Task { try await stream.start(sourceID: "fixture") }
        await session.untilEntered("open")
        start.cancel()
        do { try await start.value; Issue.record("The cancellation was lost") }
        catch { #expect(error is CancellationError) }
        #expect(session.entered == ["open"])
        session.release("open", "close")
        try await stream.stop()
        #expect(session.entered == ["open", "close"])
    }

    @Test func aCaptureStreamReportsAFailedStartAndStillClosesItsSession() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let session = HeldCaptureSession(openFailure: ScreenFixtureError.stream)
        let stream = try RemoteScreenCaptureStream(target: .init(layer: CAMetalLayer()), device: gpu, lifecycle: session.lifecycle)
        session.release("open", "close")
        await #expect(throws: ScreenFixtureError.self) { try await stream.start(sourceID: "fixture") }
        try await stream.stop()
        #expect(session.entered == ["open", "close"])
    }

    @Test func aStopThatOutlastsItsLimitIsReportedAndCarriesOnWithItsSession() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let session = HeldCaptureSession()
        session.release("open")
        let stream = try RemoteScreenCaptureStream(target: .init(layer: CAMetalLayer()), device: gpu, lifecycle: session.lifecycle,
                                                   stopLimit: .milliseconds(50))
        try await stream.start(sourceID: "fixture")
        do { try await stream.stop(); Issue.record("The held session was not reported") }
        catch { #expect((error as? RemoteScreenError)?.identifier == "remote-screen-capture-stop") }
        #expect(session.entered == ["open", "close"])
        // Asking again waits for the same stop, and it does not close twice.
        await #expect(throws: RemoteScreenError.self) { try await stream.stop() }
        session.release("close")
        await session.untilLeft("close")
        try await stream.stop()
        #expect(session.entered == ["open", "close"])
    }

    @Test func aCaptureStreamKeepsItsFramesAndBoundUntilTheGPUFinishesWithoutWaitingOnItsQueue() async throws {
        let gpu = try #require(MTLCreateSystemDefaultDevice())
        let gate = try #require(gpu.makeSharedEvent())
        let session = HeldCaptureSession()
        session.release("open", "close")
        let submissions = Mutex(0)
        var lifecycle = session.lifecycle
        lifecycle.encoding = { [gate] buffer in
            submissions.withLock { $0 += 1 }
            buffer.encodeWaitForEvent(gate, value: 1)
        }
        let layer = CAMetalLayer()
        layer.device = gpu
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        let stream = try RemoteScreenCaptureStream(target: .init(layer: layer), device: gpu, lifecycle: lifecycle,
                                                   stopLimit: .milliseconds(100))
        var events = stream.events.makeAsyncIterator()
        // Only its retain count is read after the stream has it.
        nonisolated(unsafe) let first = try capturedFrame(width: 4, height: 2, bgra: [0x10, 0x20, 0x30, 0xFF])
        let retainedByTest = CFGetRetainCount(first)
        await stream.receive(first)
        guard case .frameSize(let size)? = await events.next() else { Issue.record("The first frame was not reported"); return }
        layer.drawableSize = size
        await stream.acceptDrawableSize(size)
        // The first frame's copy is held by the GPU; the next fills the bound, and later ones only replace the waiting frame.
        for _ in 0..<3 { await stream.receive(try capturedFrame(width: 4, height: 2, bgra: [0x40, 0x50, 0x60, 0xFF])) }
        #expect(submissions.withLock { $0 } == RemoteScreenCaptureStream.maximumFramesInFlight)
        #expect(CFGetRetainCount(first) > retainedByTest)

        do { try await stream.stop(); Issue.record("The held GPU work was not reported") }
        catch { #expect((error as? RemoteScreenError)?.identifier == "remote-screen-capture-stop") }
        // The stop gave up waiting but not the frame, and its queue still answers.
        await stream.acceptDrawableSize(size)
        await #expect(throws: RemoteScreenError.self) { try await stream.snapshot() }
        #expect(CFGetRetainCount(first) > retainedByTest)
        #expect(submissions.withLock { $0 } == RemoteScreenCaptureStream.maximumFramesInFlight)

        gate.signaledValue = 1
        let deadline = ContinuousClock.now + .seconds(10)
        var stopped = false
        while !stopped, ContinuousClock.now < deadline {
            do { try await stream.stop(); stopped = true } catch {}
        }
        #expect(stopped)
        while CFGetRetainCount(first) > retainedByTest, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(CFGetRetainCount(first) == retainedByTest)
    }

    @Test func aCaptureSourceChoiceBelongsToOneCoreDeviceAndIsRequiredBeforeConnecting() async throws {
        let suite = "dev.lynnswap.NeoSimulator.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = ScreenCaptureSourceCatalog(defaults: defaults)
        let transport = ScreenFixtureTransport()
        var attempts = 0
        let session = RemoteDeviceScreenSession(device: try device(), captureSources: catalog) { _, _, _ in
            attempts += 1
            if attempts == 1 { throw RemoteScreenCaptureSourceError(reason: .unchosen) }
            return transport
        }
        #expect(session.captureSource == nil)
        await #expect(throws: RemoteScreenCaptureSourceError.self) { try await session.start() }
        #expect(session.state == .failed && session.needsCaptureSource)
        let source = RemoteScreenCaptureSource(name: "Fixture Device", uniqueID: "opaque-capture-identity")
        session.chooseCaptureSource(source)
        #expect(session.captureSource == source && catalog.chosenSource(for: "hardware-identifier") == nil)
        try await session.start()
        #expect(session.state == .connected && !session.needsCaptureSource)
        let other = RemoteDeviceScreenSession(device: try device(identifier: "other-command-identifier"), captureSources: catalog) { _, _, _ in
            ScreenFixtureTransport()
        }
        other.chooseCaptureSource(source)
        #expect(other.captureSource == source && session.captureSource == nil)
        try await session.stop()
    }

    @Test func appResizeReplacesOneTransportAndRetiresOldFramesAndInputs() async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport()
        dedicated.automaticFrames = true
        dedicated.inputCapabilities = [.digitizer]
        let restored = ScreenFixtureTransport()
        let resize = ScreenResizeFixtureTransport()
        var targets: [String?] = []
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            targets.append(target)
            return targets.count == 1 ? primary : target == nil ? restored : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        try await session.sendKey(4, state: .down)
        try await session.startAppResize(size: CGSize(width: 400, height: 600))
        #expect(primary.closed && primary.downKeys.isEmpty)
        #expect(targets == [nil, resize.assertion.displayUniqueID])
        #expect(session.isResizingApp && session.hasReceivedFrame && session.canResizeApp)
        primary.emit(.attributes(RemoteDeviceVideoAttributes(aspectRatio: .zero, contentsRect: .zero, scaleFactor: 0, orientation: nil)))
        primary.emit(.failure(ScreenFixtureError.stream))
        #expect(session.state == .connected && session.videoAttributes?.scaleFactor == 2)
        try await session.sendTouch(at: CGPoint(x: 0.2, y: 0.7), phase: .began)
        #expect(dedicated.pressed.touch != nil && primary.pressed.touch == nil)
        session.resizeApp(to: CGSize(width: 900, height: 100))
        var adjustments = resize.assertion.adjusted.stream.makeAsyncIterator()
        #expect(await adjustments.next() == CGSize(width: 800, height: 200))
        resize.assertion.emit(size: CGSize(width: 700, height: 300))
        await wait(session) { session.appResizeGeometry?.resolvedSize == CGSize(width: 700, height: 300) }
        resize.assertion.adjustmentError = ScreenFixtureError.stream
        session.resizeApp(to: CGSize(width: 400, height: 400))
        await wait(session) { session.lastError is ScreenFixtureError }
        #expect(session.state == .connected && session.isResizingApp)
        try await session.stopAppResize()
        #expect(dedicated.closed && dedicated.pressed.touch == nil && resize.assertion.invalidated)
        #expect(targets == [nil, resize.assertion.displayUniqueID, nil])
        #expect(session.state == .connected && !session.isResizingApp && !session.hasReceivedFrame && session.videoAttributes == nil)
        dedicated.emit(.frameReceived)
        #expect(!session.hasReceivedFrame)
        try await session.stop()
    }

    @Test func resizeWaitsForDecodedPixelsAndAcceptedCaptureBeforeReplacingTheDisplay() async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport()
        let resize = ScreenResizeFixtureTransport()
        let capture = ScreenFixtureGate()
        primary.onCapture = { await capture.hold() }
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            target == nil ? primary : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        let screenshot = Task { try await session.captureScreenshot() }
        await capture.wait()
        let switching = Task { try await session.startAppResize(size: CGSize(width: 400, height: 600)) }
        await wait(session) { session.isChangingDisplay }
        #expect(!primary.closed && !session.canCaptureScreenshot && session.inputCapabilities.isEmpty)
        capture.resume()
        _ = try await screenshot.value
        await dedicated.waitUntilStarting()
        #expect(session.isChangingDisplay && !session.canRecordScreen)
        dedicated.emit(.frameReceived)
        #expect(session.isChangingDisplay)
        dedicated.emit(.attributes(.init(aspectRatio: CGSize(width: 400, height: 600), contentsRect: CGRect(x: 0, y: 0, width: 1, height: 1), scaleFactor: 2, orientation: .portrait)))
        try await switching.value
        #expect(!session.isChangingDisplay && session.hasReceivedFrame)
        try await session.stop()
    }

    @Test func recordingUsesTheResizeIdentityAndBlocksBothExplicitSwitches() async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport()
        dedicated.automaticFrames = true
        let restored = ScreenFixtureTransport()
        let handle = ScreenResizeRecordingHandle()
        primary.recordingHandle = handle
        dedicated.recordingHandle = handle
        let resize = ScreenResizeFixtureTransport()
        var count = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            count += 1
            return count == 1 ? primary : target == nil ? restored : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        try await session.startRecording()
        await #expect(throws: RemoteScreenError.self) { try await session.startAppResize(size: CGSize(width: 400, height: 600)) }
        #expect(!primary.closed && handle.stops == 0)
        try await session.stopRecording()
        session.discardCompletedRecording()
        try await session.startAppResize(size: CGSize(width: 400, height: 600))
        await #expect(throws: RemoteScreenError.self) { try await session.startRecording(displayUniqueID: "another-display") }
        try await session.startRecording()
        #expect(dedicated.recordedDisplay == resize.assertion.displayUniqueID && !session.canResizeApp)
        await #expect(throws: RemoteScreenError.self) { try await session.stopAppResize() }
        #expect(!dedicated.closed && handle.stops == 1)
        handle.failStop = true
        let drain = ScreenFixtureGate()
        session.prepareForDisplayChange = { await drain.hold() }
        let releases = dedicated.releases
        resize.assertion.guestInvalidates()
        await drain.wait()
        #expect(session.isChangingDisplay && !dedicated.closed && dedicated.releases == releases && handle.stops == 1)
        drain.resume()
        await wait(session) { session.state == .failed && !session.isChangingDisplay }
        #expect(session.hasUnfinishedRecording && !dedicated.closed)
        session.prepareForDisplayChange = nil
        handle.failStop = false
        try await session.stopRecording()
        try await session.stopAppResize()
        #expect(!session.hasUnfinishedRecording && session.completedRecording != nil && dedicated.closed)
        try await session.stop()
    }

    @Test func failedResizeCleanupKeepsTheAssertionAndTransportUntilRetry() async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport()
        let restored = ScreenFixtureTransport()
        let resize = ScreenResizeFixtureTransport()
        dedicated.failStart = true
        dedicated.failCleanup = true
        var count = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            count += 1
            return count == 1 ? primary : target == nil ? restored : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        do {
            try await session.startAppResize(size: CGSize(width: 400, height: 600))
            Issue.record("Failed dedicated startup was accepted")
        } catch {
            #expect(error.localizedDescription.contains("fixture stream failed") && error.localizedDescription.contains("fixture cleanup failed"))
        }
        #expect(session.state == .failed && session.isResizingApp && !resize.assertion.invalidated && count == 2)
        dedicated.failCleanup = false
        try await session.stopAppResize()
        #expect(dedicated.closed && resize.assertion.invalidated && session.state == .connected && count == 3)
        try await session.stop()
    }

    @Test func cancellationAfterAssertionAcquisitionUnwindsAndRestoresPrimary() async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport(suspendStart: true)
        let restored = ScreenFixtureTransport()
        let resize = ScreenResizeFixtureTransport()
        var count = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            count += 1
            return count == 1 ? primary : target == nil ? restored : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        let switching = Task { try await session.startAppResize(size: CGSize(width: 400, height: 600)) }
        await dedicated.waitUntilStarting()
        switching.cancel()
        dedicated.finishStarting()
        await #expect(throws: CancellationError.self) { try await switching.value }
        #expect(dedicated.closed && resize.assertion.invalidated && session.state == .connected && !session.isResizingApp)
        try await session.stop()
    }

    @Test func screenShutdownCancelsAndDrainsADedicatedTransportThatIsStillStarting() async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport(suspendStart: true)
        let resize = ScreenResizeFixtureTransport()
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            target == nil ? primary : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        let switching = Task { try await session.startAppResize(size: CGSize(width: 400, height: 600)) }
        await dedicated.waitUntilStarting()
        try await session.stop()
        await #expect(throws: CancellationError.self) { try await switching.value }
        #expect(dedicated.closed && resize.assertion.invalidated && session.state == .stopped && !session.isResizingApp)
    }

    @Test func aFailedPrimaryRestorationDoesNotReportTheScreenAsConnected() async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport()
        dedicated.automaticFrames = true
        let restored = ScreenFixtureTransport()
        restored.failStart = true
        let resize = ScreenResizeFixtureTransport()
        var count = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            count += 1
            return count == 1 ? primary : target == nil ? restored : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        try await session.startAppResize(size: CGSize(width: 400, height: 600))
        await #expect(throws: ScreenFixtureError.self) { try await session.stopAppResize() }
        #expect(session.state == .failed && !session.isResizingApp && dedicated.closed && resize.assertion.invalidated)
        #expect(session.inputCapabilities.isEmpty && !session.canCaptureScreenshot)
        try await session.stop()
        #expect(restored.closed && session.state == .stopped)
    }

    @Test(arguments: [false, true])
    func shutdownReleasesAResourceAcquiredInsideLateStartup(failCleanup: Bool) async throws {
        let primary = ScreenFixtureTransport(), dedicated = ScreenFixtureTransport()
        let resize = ScreenResizeFixtureTransport()
        let acquisition = ScreenFixtureGate()
        let resource = ScreenFixtureResource()
        resource.failRelease = failCleanup
        dedicated.acquireResource = { await acquisition.hold(); return resource }
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            target == nil ? primary : dedicated
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        let switching = Task { try await session.startAppResize(size: CGSize(width: 400, height: 600)) }
        await acquisition.wait()
        var stops = dedicated.stopEvents.stream.makeAsyncIterator()
        let shutdown = Task { try await session.stop() }
        await stops.next()
        #expect(dedicated.ownedResource == nil && !resource.released)
        acquisition.resume()
        if failCleanup {
            do { try await shutdown.value; Issue.record("Late resource cleanup failure was lost") }
            catch {
                #expect(error.localizedDescription.contains("fixture cleanup failed"))
                #expect(error.localizedDescription.contains(CancellationError().localizedDescription))
            }
            #expect(session.state == .failed && session.nativeInputView != nil)
            #expect(dedicated.ownedResource === resource && !resource.released)
            resource.failRelease = false
            try await session.stop()
        } else {
            try await shutdown.value
        }
        await #expect(throws: CancellationError.self) { try await switching.value }
        #expect(resource.released && dedicated.ownedResource == nil)
        #expect(session.state == .stopped && session.nativeInputView == nil)
    }

    @Test func aCancelledPrimaryFactoryRetainsItsFailedCleanupOwner() async throws {
        let connection = ScreenFixtureTransport()
        let resource = ScreenFixtureResource()
        resource.failRelease = true
        connection.ownedResource = resource
        let factory = ScreenFixtureGate()
        let session = RemoteDeviceScreenSession(device: try device()) { _, _, _ in
            await factory.hold()
            return connection
        }
        let starting = Task { try await session.start() }
        await factory.wait()
        starting.cancel()
        factory.resume()
        do { try await starting.value; Issue.record("Cancelled startup cleanup failure was lost") }
        catch {
            #expect(error.localizedDescription.contains("fixture cleanup failed"))
            #expect(error.localizedDescription.contains(CancellationError().localizedDescription))
        }
        #expect(session.nativeInputView != nil && connection.ownedResource === resource && !resource.released)
        resource.failRelease = false
        try await session.stop()
        #expect(resource.released && connection.ownedResource == nil)
        #expect(session.state == .stopped && session.nativeInputView == nil)
    }

    @Test func duplicateGuestEventsJoinTheRestoreWaitingForRecording() async throws {
        let primary = ScreenFixtureTransport(), dedicated = ScreenFixtureTransport(), restored = ScreenFixtureTransport()
        dedicated.automaticFrames = true
        let resize = ScreenResizeFixtureTransport()
        let recording = ScreenResizeRecordingHandle()
        let finishing = ScreenFixtureGate()
        recording.stopGate = finishing
        dedicated.recordingHandle = recording
        var primaryConnections = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            if target != nil { return dedicated }
            primaryConnections += 1
            return primaryConnections == 1 ? primary : restored
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        try await session.startAppResize(size: CGSize(width: 400, height: 600))
        try await session.startRecording()
        dedicated.emit(.disconnected)
        await finishing.wait()
        #expect(session.isChangingDisplay && session.hasUnfinishedRecording)
        dedicated.emit(.disconnected)
        var invalidations = resize.assertion.invalidationReturns.stream.makeAsyncIterator()
        resize.assertion.guestInvalidates()
        await invalidations.next()
        finishing.resume()
        await wait(session) { !session.isChangingDisplay }
        #expect(session.state == .connected && primaryConnections == 2)
        #expect(session.nativeInputView === restored.nativeInputView && !session.isResizingApp)
        #expect(session.completedRecording != nil && !session.hasUnfinishedRecording && recording.stops == 1)
        try await session.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedResizeSessionIsReportedOnceThePrimaryDisplayReturns() async throws {
        let primary = ScreenFixtureTransport(), dedicated = ScreenFixtureTransport(), restored = ScreenFixtureTransport()
        dedicated.automaticFrames = true
        let resize = ScreenResizeFixtureTransport()
        var primaryConnections = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            if target != nil { return dedicated }
            primaryConnections += 1
            return primaryConnections == 1 ? primary : restored
        }
        // A report while the display is still changing would describe a screen that is not shown yet.
        var reports: [(error: any Error, restored: Bool)] = []
        let reported = AsyncStream<Void>.makeStream()
        session.onAppResizeFailure = { [unowned session] in
            reports.append(($0, session.state == .connected && !session.isChangingDisplay && !session.isResizingApp))
            reported.continuation.yield()
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        try await session.startAppResize(size: CGSize(width: 400, height: 600))
        resize.assertion.failUpdates(ScreenFixtureError.stream)
        var arrivals = reported.stream.makeAsyncIterator()
        await arrivals.next()
        #expect(primaryConnections == 2 && session.lastError is ScreenFixtureError)
        try await session.stop()
        #expect(reports.count == 1 && reports.first?.error is ScreenFixtureError && reports.first?.restored == true)
    }

    @Test(arguments: [false, true])
    func shutdownReclaimsAPrimaryTransportReturnedAfterCancellation(failCleanup: Bool) async throws {
        let primary = ScreenFixtureTransport()
        let dedicated = ScreenFixtureTransport(suspendStart: true)
        let restored = ScreenFixtureTransport(failCleanup: failCleanup)
        let resize = ScreenResizeFixtureTransport()
        let restoration = ScreenFixtureGate()
        var count = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in resize }) { _, _, target in
            count += 1
            if count == 1 { return primary }
            if target != nil { return dedicated }
            await restoration.hold()
            return restored
        }
        try await session.start()
        await wait(session) { session.canResizeApp }
        let switching = Task { try await session.startAppResize(size: CGSize(width: 400, height: 600)) }
        await dedicated.waitUntilStarting()
        switching.cancel()
        dedicated.finishStarting()
        await restoration.wait()
        let shutdown = Task { try await session.stop() }
        await wait(session) { session.state == .stopping }
        restoration.resume()
        if failCleanup {
            do { try await shutdown.value; Issue.record("Cleanup failure was lost") }
            catch {
                #expect(error.localizedDescription.contains("fixture cleanup failed"))
                #expect(error.localizedDescription.contains(CancellationError().localizedDescription))
            }
        } else {
            try await shutdown.value
            #expect(session.state == .stopped)
        }
        await #expect(throws: CancellationError.self) { try await switching.value }
        #expect(restored.releases > 0)
        if failCleanup {
            #expect(session.state == .failed && !restored.closed && session.nativeInputView != nil)
            #expect(session.lastError?.localizedDescription.contains("fixture cleanup failed") == true)
            restored.failCleanup = false
            try await session.stop()
        }
        #expect(session.state == .stopped && restored.closed && session.nativeInputView == nil)
        restored.emit(.connected)
        #expect(session.state != .connected && session.nativeInputView == nil)
    }

    @Test(arguments: [false, true])
    func optionalResizePreparationFailureKeepsThePrimaryScreen(observationFailure: Bool) async throws {
        let primary = ScreenFixtureTransport()
        let resize = ScreenResizeFixtureTransport()
        resize.eligibilityError = ScreenFixtureError.stream
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in
            if !observationFailure { throw ScreenFixtureError.stream }
            return resize
        }) { _, _, _ in primary }
        var failures: [any Error] = []
        session.onAppResizeFailure = { failures.append($0) }
        try await session.start()
        #expect(session.state == .connected && !primary.closed && session.canCaptureScreenshot)
        #expect(session.inputCapabilities == [.keyboard] && !session.supportsAppResize)
        #expect(session.lastError is ScreenFixtureError && failures.count == 1 && failures.first is ScreenFixtureError)
        if session.state == .connected {
            try await session.sendKey(4, state: .down)
            _ = try await session.captureScreenshot()
            #expect(primary.downKeys == [4])
        }
        try await session.stop()
    }

    @Test func reconnectSubscribesToTheNewResizeEligibilitySource() async throws {
        let first = ScreenResizeFixtureTransport()
        let startingObservation = ScreenFixtureGate()
        first.eligibilityGate = startingObservation
        let next = ScreenResizeFixtureTransport()
        next.initialEligibility = .unavailable
        let primary = ScreenFixtureTransport()
        var connections = 0
        let session = RemoteDeviceScreenSession(device: try device(), makeResizeTransport: { _ in
            connections += 1
            return connections == 1 ? first : next
        }) { _, _, _ in connections == 0 ? primary : ScreenFixtureTransport() }
        let startup = Task { try await session.start() }
        await startingObservation.wait()
        var stops = primary.stopEvents.stream.makeAsyncIterator()
        let shutdown = Task { try await session.stop() }
        await stops.next()
        startingObservation.resume()
        await #expect(throws: CancellationError.self) { try await startup.value }
        try await shutdown.value
        #expect(!session.supportsAppResize && !session.canResizeApp)
        try await session.start()
        #expect(connections == 2 && session.supportsAppResize && !session.canResizeApp)
        next.eligibilityUpdates.yield(.eligible)
        await wait(session) { session.canResizeApp }
        if case .terminated = first.eligibilityUpdates.yield(.unavailable) {}
        else { Issue.record("A cancelled startup left its old eligibility observer alive") }
        first.eligibilityUpdates.finish(throwing: ScreenFixtureError.stream)
        #expect(session.supportsAppResize && session.canResizeApp && session.lastError == nil)
        try await session.stop()
    }

    @Test func optionalBindingDiagnosticsPreserveFailuresAndUnverifiedBoundaries() async throws {
        typealias Preparation = NativeRuntimeValidationReport.Preparation
        let unchecked = ["device capability and service I/O"]
        let prepared = await Preparation.check("prepared", unverified: unchecked, load: {}, prepare: {})
        let missing = await Preparation.check("missing", unverified: unchecked, load: {}, prepare: {
            throw ABIResolutionError.imageNotLoaded
        })
        var attemptedPreparation = false
        let failed = await Preparation.check("failed", unverified: unchecked, load: {
            throw ScreenFixtureError.stream
        }, prepare: { attemptedPreparation = true })
        #expect(!attemptedPreparation)
        #expect(prepared.status == .prepared && prepared.detail == nil)
        #expect(missing.status == .unavailable && missing.stage == .preparingBindings && missing.detail != nil)
        #expect(failed.status == .failed && failed.stage == .loadingFramework && failed.detail != nil)
        let report = NativeRuntimeValidationReport(optionalBindings: [prepared, missing, failed])
        let decoded = try JSONDecoder().decode(NativeRuntimeValidationReport.self, from: JSONEncoder().encode(report))
        #expect(decoded == report && decoded.optionalBindings.allSatisfy { $0.unverified == unchecked })
    }

    @Test func finderBindingsPrepareWithoutOpeningADeviceOrFinder() async throws {
        try await CoreDeviceRuntime.loadDeviceKit()
        _ = try await DeviceKitFinder.Bindings(runtime: .shared)
    }

    @Test func standByPreparationAcceptsTheTypedThrowingRequirementWithoutPresentStandBy() async throws {
        let entry = try await CoreDeviceStandBy.PresentationMethod.resolve { entry in
            if entry == .present {
                throw ABIResolutionError.declarationNotFound(.init(machOName: entry.rawValue, language: .swift, kind: .function))
            }
        }
        #expect(entry == .show)
    }

    @Test func nearbyPairingBindingsPrepareWithoutShowingTheSheet() async throws {
        try await CoreDeviceRuntime.loadDeviceKit()
        _ = try await NativeNearbyDevicePairing.Bindings(runtime: .shared)
    }

    @Test func resizeGeometryBindingsPrepareWithoutADeviceOrAssertion() async throws {
        try await CoreDeviceRemoteScreenDevice.load("/Library/Developer/PrivateFrameworks/CoreDeviceUtilities.framework/Versions/A/CoreDeviceUtilities")
        let bindings = try await CoreDeviceAppResizeTransport.Bindings(runtime: .shared)
        _ = try await CoreDeviceAppResizeTransport.GeometryBindings(type: bindings.sceneType, abis: bindings.abis)
    }

    @Test(.timeLimit(.minutes(1)))
    func pasteboardBindingsCaptureWriteAndObserveMacPasteboardsWithoutADevice() async throws {
        try await CoreDeviceRemoteScreenDevice.load(MacHIDServiceLookup.coreDeviceUtilitiesPath)
        let bindings = try await CoreDevicePasteboardTransport.Bindings(runtime: .shared)
        let source = NSPasteboard(name: NSPasteboard.Name("dev.lynnswap.NeoSimulatorTests.\(UUID().uuidString)"))
        let destination = NSPasteboard(name: NSPasteboard.Name("dev.lynnswap.NeoSimulatorTests.\(UUID().uuidString)"))
        defer { source.releaseGlobally(); destination.releaseGlobally() }
        source.clearContents()
        source.setString("copied", forType: .string)
        // Captures, observations, and device reads all pass the same data policy.
        _ = try await bindings.capture(source)
        let snapshot = try await bindings.capture(source)
        #expect(!bindings.policy.isConsumed)
        // The snapshot keeps the change count it was captured at, and its data, after the source changes again.
        let captured = Int64(source.changeCount)
        source.clearContents()
        source.setString("later", forType: .string)
        #expect(try bindings.version(snapshot)?.changeCount == captured && Int64(source.changeCount) != captured)
        #expect(try bindings.write(snapshot, destination) == destination.changeCount)
        #expect(destination.string(forType: .string) == "copied")
        // The destination keeps the source's origin, so that its change does not go back.
        let received = try await bindings.capture(destination)
        #expect(try bindings.isTransferred(received))
        // A pasteboard that relays a restored change to a device holds the change's items as its own change, without
        // the origin the change named.
        let relay = NSPasteboard(name: NSPasteboard.Name("dev.lynnswap.NeoSimulatorTests.\(UUID().uuidString)"))
        defer { relay.releaseGlobally() }
        _ = try bindings.write(bindings.unstampedCopy(received), relay)
        let relayed = try await bindings.capture(relay)
        #expect(try !bindings.isTransferred(relayed) && bindings.version(relayed)?.changeCount == Int64(relay.changeCount))
        #expect(relay.string(forType: .string) == "copied")
        // The observation reports a copy made on the Mac as the Mac's own, which goes to the device, with the change
        // count that the copy left. Copying repeats until the first report because the framework decides when its
        // observation starts.
        var changeCounts = [source.changeCount]
        let copying = Task {
            while true {
                try await Task.sleep(for: .milliseconds(100))
                source.clearContents()
                source.setString("copied", forType: .string)
                changeCounts.append(source.changeCount)
            }
        }
        defer { copying.cancel() }
        var transferred: Bool?
        var reported: Int64?
        do {
            try await bindings.macSnapshots.forEach(bindings.changes(source)) { change in
                transferred = try bindings.isTransferred(change)
                reported = try bindings.version(change)?.changeCount
                throw CancellationError()
            }
        } catch is CancellationError {}
        #expect(transferred == false)
        #expect(reported.map { changeCounts.contains(Int($0)) } == true)
    }

    @Test func displayGeometryBindingsReadDeviceKitPointSizesWithoutADevice() async throws {
        try await CoreDeviceDisplayGeometry.loadRuntime()
        let runtime = ABIRuntime.shared
        let bindings = try await CoreDeviceDisplayGeometry.Bindings(runtime: runtime)
        let sizeType = try runtime.resolveAndWait(.swift(.type("DeviceKit.DisplaySize")))
        let makeSize = try sizeType.resolveAndWait(.swift(.initializer("init(pixelSize:uiScale:)",
            as: ((CGSize, CGFloat) -> NativeSwiftValue).self, valueABIs: bindings.abis)))
        let size = try unsafe makeSize.unsafeInvoke(CGSize(width: 300, height: 600), 2)
        #expect(try unsafe bindings.pointSize.unsafeInvoke(on: size) == CGSize(width: 150, height: 300))
        // The device frame and the video's display region read the same size in DeviceKit's pixel and scale terms.
        #expect(try unsafe bindings.pixelSize.unsafeInvoke(on: size) == CGSize(width: 300, height: 600))
        let frame = try await CoreDeviceDisplayGeometry.FrameBindings(runtime: runtime, abis: bindings.abis)
        #expect(try unsafe frame.scale.unsafeInvoke(on: size) == 2)
    }

    @Test func touchesNameADisplayThatIsNotThePrimaryOne() async throws {
        try await CoreDeviceRemoteScreenDevice.load("/Library/Developer/PrivateFrameworks/CoreDeviceUtilities.framework/Versions/A/CoreDeviceUtilities")
        let target = try ABIRuntime.shared.resolveAndWait(.swift(.type("CoreDevice.DigitizerTarget")))
        #expect(CoreDeviceScreenInput.digitizerTarget(forDisplay: nil) == "mainScreen")
        // An iPhone Duo's inner display has CoreDevice's display identifier 2.
        #expect(CoreDeviceScreenInput.digitizerTarget(forDisplay: 2) == "display2")
        // Every name is a target that CoreDevice declares, including for an identifier beyond its numbered displays.
        for display in [nil, 1, 10, 11] as [UInt32?] {
            _ = try target.makeEnumCase(named: CoreDeviceScreenInput.digitizerTarget(forDisplay: display))
        }
    }

    @Test func nativeTouchscreenDescriptorsPreserveANonLegacyDisplayIdentity() async throws {
        try await CoreDeviceRemoteScreenDevice.load("/Library/Developer/PrivateFrameworks/CoreDeviceUtilities.framework/Versions/A/CoreDeviceUtilities")
        let runtime = ABIRuntime.shared
        let descriptor = try await CoreDeviceHIDService.touchscreenDescriptor(displayID: 0x35, uniqueID: "resized-app-display", runtime: runtime)
        let descriptorType = try runtime.resolveAndWait(.swift(.type("CoreDevice.HIDServiceDescriptor")))
        let serviceIDType = try runtime.resolveAndWait(.swift(.type("CoreDevice.HIDServiceID")))
        let abis: [NativeSwiftType: NativeType] = [descriptorType: try .opaque(named: descriptorType.name),
            serviceIDType: try .opaque(named: serviceIDType.name)]
        let serviceID = try descriptorType.resolveAndWait(.swift(.getter("serviceID", as: (() -> NativeSwiftValue).self,
            valueABIs: abis, receiverABI: abis[descriptorType])))
        let uniqueID = try descriptorType.resolveAndWait(.swift(.getter("displayIdentifier", as: (() -> String?).self,
            valueABIs: abis, receiverABI: abis[descriptorType])))
        let displayID = try serviceIDType.resolveAndWait(.swift(.getter("touchscreenDisplayID", as: (() -> UInt32?).self,
            valueABIs: abis, receiverABI: abis[serviceIDType])))
        let actual = try unsafe displayID.unsafeInvoke(on: serviceID.unsafeInvoke(on: descriptor))
        #expect(actual == 0x35, "Actual display ID: \(String(describing: actual))")
        #expect(try unsafe uniqueID.unsafeInvoke(on: descriptor) == "resized-app-display")
    }

    @Test func dedicatedReportsRoundTripThroughTheInstalledUniversalHIDValueAPIs() async throws {
        let runtime = ABIRuntime.shared
        let systemURL = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/UniversalHID.framework/Versions/A/UniversalHID")
        let coreDeviceURL = URL(fileURLWithPath: "/Library/Developer/PrivateFrameworks/CoreDevice.framework/Versions/A/Frameworks/UniversalHID.framework/Versions/A/UniversalHID")
        try await CoreDeviceRemoteScreenDevice.load(systemURL.path)
        try await CoreDeviceRemoteScreenDevice.load(coreDeviceURL.path)
        let systemImage = try #require(runtime.resolveImagesAndWait(matching: .path(systemURL)).first)
        let image = try #require(runtime.resolveImagesAndWait(matching: .path(coreDeviceURL)).first)
        try #require(image != systemImage)
        let builder = try await CoreDeviceDigitizerReports(runtime: runtime)
        let digitizer = try runtime.resolveAndWait(.swift(.type("UniversalHID.DigitizerReport")), in: .image(image), loading: .loadedOnly)
        let contact = try runtime.resolveAndWait(.swift(.type("UniversalHID.DigitizerContact")), in: .image(image), loading: .loadedOnly)
        let abis = builder.abis
        let make = try digitizer.resolveAndWait(.swift(.initializer("init(_report:)", as: ((NativeSwiftValue) -> NativeSwiftValue).self, valueABIs: abis)))
        let receiver = try #require(abis[digitizer])
        let count = try digitizer.resolveAndWait(.swift(.getter("contactCount", as: (() -> UInt8).self, valueABIs: abis, receiverABI: receiver)))
        let readContact = try digitizer.resolveAndWait(.swift(.method("contact(atIndex:)", as: ((Int) -> NativeSwiftValue).self, valueABIs: abis, receiverABI: receiver)))
        let contactReceiver = try #require(abis[contact])
        let x = try contact.resolveAndWait(.swift(.getter("x", as: (() -> Double).self, valueABIs: abis, receiverABI: contactReceiver)))
        let y = try contact.resolveAndWait(.swift(.getter("y", as: (() -> Double).self, valueABIs: abis, receiverABI: contactReceiver)))
        let touch = try contact.resolveAndWait(.swift(.getter("touch", as: (() -> Bool).self, valueABIs: abis, receiverABI: contactReceiver)))
        let range = try contact.resolveAndWait(.swift(.getter("range", as: (() -> Bool).self, valueABIs: abis, receiverABI: contactReceiver)))
        let indexValue = try contact.resolveAndWait(.swift(.getter("index", as: (() -> Int).self, valueABIs: abis, receiverABI: contactReceiver)))
        let identity = try digitizer.resolveAndWait(.swift(.method("contactIdentity(atIndex:)", as: ((Int) -> UInt8?).self, valueABIs: abis, receiverABI: receiver)))
        let edge = try digitizer.resolveAndWait(.swift(.method("contactSwipeLeft(atIndex:)", as: ((Int) -> Bool?).self, valueABIs: abis, receiverABI: receiver)))
        for phase in [RemoteDeviceTouchPhase.began, .ended] {
            let payload = try builder.make(point: CGPoint(x: 0.25, y: 0.75), second: CGPoint(x: 0.8, y: 0.2), phase: phase, edge: .left)
            #expect(payload.type.image == image)
            let value = try unsafe make.unsafeInvoke(payload)
            #expect(try unsafe count.unsafeInvoke(on: value) == 2)
            for index in 0..<2 {
                let valueContact = try unsafe readContact.unsafeInvoke(on: value, index)
                let expected = index == 0 ? CGPoint(x: 0.25, y: 0.75) : CGPoint(x: 0.8, y: 0.2)
                #expect(abs(try unsafe x.unsafeInvoke(on: valueContact) - Double(expected.x)) < 0.001)
                #expect(abs(try unsafe y.unsafeInvoke(on: valueContact) - Double(expected.y)) < 0.001)
                #expect(try unsafe touch.unsafeInvoke(on: valueContact) == (phase != .ended))
                #expect(try unsafe range.unsafeInvoke(on: valueContact) == (phase != .ended))
                #expect(try unsafe indexValue.unsafeInvoke(on: valueContact) == index + 1)
                #expect(try unsafe identity.unsafeInvoke(on: value, index) == UInt8(index + 1))
                #expect(try unsafe edge.unsafeInvoke(on: value, index) == true)
            }
        }
        let handoff = try unsafe make.unsafeInvoke(builder.make(contacts: [
            NativeTouchContact(id: 2, point: CGPoint(x: 0.1, y: 0.5), isTouching: false),
            NativeTouchContact(id: 1, point: CGPoint(x: 0.7, y: 0.5), isTouching: true),
        ]))
        #expect(try unsafe identity.unsafeInvoke(on: handoff, 0) == 2)
        #expect(try unsafe identity.unsafeInvoke(on: handoff, 1) == 1)
        #expect(try unsafe !touch.unsafeInvoke(on: readContact.unsafeInvoke(on: handoff, 0)))
        #expect(try unsafe touch.unsafeInvoke(on: readContact.unsafeInvoke(on: handoff, 1)))
    }

    @Test func trackpadPinchesBecomeScaleReportsForAServiceThatCarriesTheirTrackpad() async throws {
        let runtime = ABIRuntime.shared
        let bindings = try await NativeTrackpadBindings(runtime: runtime)
        // The properties a Mac trackpad's HID service lists, as the built-in and Magic Trackpad drivers do.
        let descriptor = try bindings.descriptor(serviceID: 0x1234, properties: [
            "PrimaryUsagePage": 1, "PrimaryUsage": 2, "Product": "Fixture Trackpad", "DeviceUsagePairs": [
                ["DeviceUsagePage": 1, "DeviceUsage": 2], ["DeviceUsagePage": 1, "DeviceUsage": 1],
                ["DeviceUsagePage": 13, "DeviceUsage": 5], ["DeviceUsagePage": 65280, "DeviceUsage": 12],
            ],
        ])
        // The guest service carries the trackpad under its registry ID, and hides its pointer while clicks touch the screen.
        let service = try GuestPointerService(descriptor)
        #expect(service.serviceID == 0x1234 && service.isPointer && service.hidesPointer == true)
        #expect(service.routesPastShellPolicy == true)
        let shared = try GuestPointerService(await CoreDeviceHIDService.touchscreenGestureDescriptor(runtime: runtime))
        #expect(shared.serviceID != service.serviceID && shared.isPointer)
        // A synthesized pinch has no sender, so it reaches no trackpad's service.
        #expect(try bindings.lookup.sender(of: trackpadPinch(.began, sender: nil)) == 0)

        let translator = try bindings.makeTranslator()
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let scale = try CoreDeviceHIDService.universalHIDType("ScaleReport", runtime: runtime)
        let pointer = try CoreDeviceHIDService.universalHIDType("AbsolutePointerReport", runtime: runtime)
        let reportID = try CoreDeviceHIDService.universalHIDType("ReportID", runtime: runtime)
        let phase = try CoreDeviceHIDService.universalHIDType("HIDEventPhase", runtime: runtime)
        let abis: [NativeSwiftType: NativeType] = [
            report.type: report.abi,
            scale: try .structure(named: scale.name, fields: [.uint64, .uint64]),
            pointer: try .structure(named: pointer.name, fields: [.uint64, .uint64]),
            reportID: try .structure(named: reportID.name, fields: [.uint8]),
            phase: try .structure(named: phase.name, fields: [.uint8]),
        ]
        let rawID = try reportID.resolveAndWait(.swift(.getter("rawValue", as: (() -> UInt8).self, valueABIs: abis, receiverABI: abis[reportID])))
        let readID = try report.type.resolveAndWait(.swift(.getter("reportID", as: (() -> NativeSwiftValue).self, valueABIs: abis, receiverABI: report.abi)))

        // A mouse movement moves the service's hidden pointer, where its pinches happen, to the location that the screen's
        // transform maps the event's window location to; this transform turns, scales, and moves it.
        let pointerID = try pointer.resolveAndWait(.swift(.staticGetter("reportID", as: (() -> NativeSwiftValue).self, valueABIs: abis)))
        let makePointer = try pointer.resolveAndWait(.swift(.initializer("init(_report:)", as: ((NativeSwiftValue) -> NativeSwiftValue).self, valueABIs: abis)))
        let pointerX = try pointer.resolveAndWait(.swift(.getter("x", as: (() -> Double).self, valueABIs: abis, receiverABI: abis[pointer])))
        let pointerY = try pointer.resolveAndWait(.swift(.getter("y", as: (() -> Double).self, valueABIs: abis, receiverABI: abis[pointer])))
        let movement = try mouseMovement(sender: 0x1234)
        #expect(try bindings.lookup.sender(of: movement) == 0x1234)
        let location = movement.locationInWindow, target = CGPoint(x: 0.3, y: 0.8)
        let turn = CGAffineTransform(a: 0, b: 1 / 600, c: -1 / 300, d: 0, tx: 0, ty: 0)
        let moved = location.applying(turn)
        let transform = turn.concatenating(CGAffineTransform(translationX: target.x - moved.x, y: target.y - moved.y))
        let movements = try translator.reports(for: movement, coordinateTransform: transform)
        let placed = try #require(movements.first)
        let movementIDs = try movements.map { try unsafe rawID.unsafeInvoke(on: readID.unsafeInvoke(on: $0.value)) }
        #expect(try unsafe movementIDs == [rawID.unsafeInvoke(on: pointerID.unsafeInvoke())], "Report IDs \(movementIDs)")
        let position = try unsafe makePointer.unsafeInvoke(placed.value)
        #expect(abs(try unsafe pointerX.unsafeInvoke(on: position) - target.x) < 0.001)
        #expect(abs(try unsafe pointerY.unsafeInvoke(on: position) - target.y) < 0.001)

        // The trackpad's pinches still reach the device as scale reports alone.
        let scaleID = try scale.resolveAndWait(.swift(.staticGetter("reportID", as: (() -> NativeSwiftValue).self, valueABIs: abis)))
        let makeScale = try scale.resolveAndWait(.swift(.initializer("init(_report:)", as: ((NativeSwiftValue) -> NativeSwiftValue).self, valueABIs: abis)))
        let z = try scale.resolveAndWait(.swift(.getter("z", as: (() -> Double).self, valueABIs: abis, receiverABI: abis[scale])))
        let readPhase = try scale.resolveAndWait(.swift(.getter("phase", as: (() -> NativeSwiftValue).self, valueABIs: abis, receiverABI: abis[scale])))
        let rawPhase = try phase.resolveAndWait(.swift(.getter("rawValue", as: (() -> UInt8).self, valueABIs: abis, receiverABI: abis[phase])))
        func expected(_ name: String) throws -> UInt8 {
            let read = try phase.resolveAndWait(.swift(.staticGetter(name, as: (() -> NativeSwiftValue).self, valueABIs: abis)))
            return try unsafe rawPhase.unsafeInvoke(on: read.unsafeInvoke())
        }
        for (gesturePhase, name, magnification) in [(TrackpadPinchPhase.began, "began", 0.0), (.changed, "changed", 0.25),
                                                    (.changed, "changed", -0.125), (.ended, "ended", 0), (.cancelled, "canceled", 0)] {
            let pinch = try trackpadPinch(gesturePhase, magnification: magnification, sender: 0x1234)
            try #require(pinch.type == .magnify)
            // Each step goes to the service of the trackpad that sent it.
            #expect(try bindings.lookup.sender(of: pinch) == 0x1234)
            let reports = try translator.reports(for: pinch)
            // Each step reaches the device as one scale report in CoreDevice's own UniversalHID module.
            let value = try #require(reports.first)
            #expect(reports.count == 1 && value.value.type == report.type)
            #expect(try unsafe rawID.unsafeInvoke(on: readID.unsafeInvoke(on: value.value)) == rawID.unsafeInvoke(on: scaleID.unsafeInvoke()))
            let scaled = try unsafe makeScale.unsafeInvoke(value.value)
            #expect(abs(try unsafe z.unsafeInvoke(on: scaled) - magnification) < 0.001, "\(name) \(magnification)")
            #expect(try unsafe rawPhase.unsafeInvoke(on: readPhase.unsafeInvoke(on: scaled)) == expected(name), "\(name)")
        }
    }

    @Test(.enabled(if: !macTrackpads.isEmpty, "Requires a Mac trackpad"))
    func trackpadServicesCarryEachMacTrackpadAsAHiddenPointer() async throws {
        let bindings = try await NativeTrackpadBindings(runtime: .shared)
        for serviceID in macTrackpads {
            // Without the trackpad's properties, its pinches would reach no service.
            let properties = try #require(try bindings.lookup.properties(ofHIDService: serviceID))
            let service = try GuestPointerService(bindings.descriptor(serviceID: serviceID, properties: properties))
            #expect(service.serviceID == serviceID && service.isPointer && service.hidesPointer == true,
                    "Registry entry 0x\(String(serviceID, radix: 16))")
        }
    }

    @Test func eachMacTrackpadsPinchesReachTheServiceThatCarriesThatTrackpad() async throws {
        let transport = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: .shared))
        let gestures = NativeTrackpadGestures { transport }
        // Each trackpad keeps its gesture state, while senderless pointer movements share the touchscreen service.
        // A synthetic pinch and an unknown Mac sender still cannot create a trackpad.
        let onScreen = CGAffineTransform(scaleX: 1 / 2000, y: 1 / 2000)
        try await gestures.sendPointerEvent(mouseMovement(sender: 0xA), coordinateTransform: onScreen)
        for pinch in try [trackpadPinch(.began, sender: 0xA), trackpadPinch(.changed, magnification: 0.2, sender: 0xA),
                          trackpadPinch(.began, sender: 0xB), trackpadPinch(.ended, sender: 0xA), trackpadPinch(.began, sender: nil),
                          trackpadPinch(.began, sender: 0x99), trackpadPinch(.changed, magnification: 0.2, sender: 0x99)] {
            try await gestures.send(pinch, coordinateTransform: onScreen)
        }
        try await gestures.sendPointerEvent(mouseMovement(sender: nil), coordinateTransform: onScreen)
        try await gestures.sendPointerEvent(mouseMovement(sender: 0x99), coordinateTransform: onScreen)
        #expect(transport.services.map(\.sender) == [0xA, 0, 0xB] && transport.services.map(\.reports) == [4, 4, 1])
        #expect(transport.lookups == [0xA, 0, 0xB, 0x99])
        let pointers = try GuestPointerReports(runtime: .shared)
        let shared = try #require(transport.services.first { $0.sender == 0 })
        #expect(try shared.sent.allSatisfy { try pointers.placement($0) != nil })
        #expect(try transport.services.first { $0.sender == 0xB }?.sent.allSatisfy { try pointers.placement($0) == nil } == true)
        // Releasing input resets every service, so the pinch that one trackpad holds after another's ended also ends.
        try gestures.resetGestures()
        #expect(transport.services.map(\.resets) == [1, 1, 1])
        // The device invalidates the services with its gesture capability, so the trackpad's next pinch creates another.
        gestures.discardServices()
        try await gestures.send(trackpadPinch(.began, sender: 0xA))
        #expect(
            transport.services.map(\.sender) == [0xA, 0, 0xB, 0xA, 0]
                && transport.services.map(\.reports) == [4, 4, 1, 1, 0])
        try await gestures.stop()
        #expect(transport.services.last?.removes == 1)
    }

    @Test func nativePointerButtonsReachTheSharedServiceWithTheirCoordinatesAndReleases() async throws {
        let transport = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: .shared))
        let gestures = NativeTrackpadGestures { transport }
        let transform = CGAffineTransform(scaleX: 1 / 400, y: 1 / 600)
        for (type, location) in [
            (NSEvent.EventType.rightMouseDown, CGPoint(x: 100, y: 120)),
            (.rightMouseDragged, CGPoint(x: 200, y: 300)),
            (.rightMouseUp, CGPoint(x: 200, y: 300)),
        ] {
            let event = try #require(
                NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            try await gestures.sendPointerEvent(event, coordinateTransform: transform)
        }
        let shared = try #require(transport.services.first { $0.sender == 0 })
        let reports = try GuestPointerReports(runtime: .shared)
        #expect(
            try shared.sent.map(reports.placement) == [
                CGPoint(x: 0.25, y: 0.2), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.5, y: 0.5),
            ])
        #expect(try shared.sent.map(reports.buttonMask) == [2, 2, 0])
        let down = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: CGPoint(x: 200, y: 300),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 0))
        let unknown = try #require(down.cgEvent?.copy())
        unknown.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: 0x99)
        try await gestures.sendPointerEvent(#require(NSEvent(cgEvent: unknown)), coordinateTransform: transform)
        #expect(try reports.buttonMask(#require(shared.sent.last)) == 2)
        #expect(try reports.placement(#require(shared.sent.last)) == CGPoint(x: 0.5, y: 0.5))
        try gestures.resetGestures()
        try await gestures.sendPointerEvent(mouseMovement(sender: nil), coordinateTransform: transform)
        #expect(try reports.buttonMask(#require(shared.sent.last)) == 0)
        #expect(shared.resets == 1)
        try await gestures.stop()
    }

    @Test func trackpadServicesCreatedWhileGestureInputEndsAreNotKept() async throws {
        let transport = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: .shared))
        let preparing = ScreenFixtureGate()
        var holdsPreparation = true
        let gestures = NativeTrackpadGestures {
            if holdsPreparation { holdsPreparation = false; await preparing.hold() }
            return transport
        }
        // The device can invalidate the services while the first pinch prepares the transport; that pinch is not sent.
        let stale = Task { try await gestures.send(trackpadPinch(.began, sender: 0xA)) }
        await preparing.wait()
        gestures.discardServices()
        preparing.resume()
        try await #require(throws: RemoteScreenError.self) { try await stale.value }
        // A service that the device invalidates while it is created is not used; the trackpad's next pinch creates another.
        let invalidating = ScreenFixtureGate()
        transport.connecting = invalidating
        let invalidated = Task { try await gestures.send(trackpadPinch(.began, sender: 0xA)) }
        await invalidating.wait()
        gestures.discardServices()
        invalidating.resume()
        await #expect(throws: RemoteScreenError.self) { try await invalidated.value }
        transport.connecting = nil
        try await gestures.send(trackpadPinch(.began, sender: 0xA))
        #expect(transport.services.map(\.reports) == [0, 1, 0])

        // Stopping removes the services. The pinch that creates one meanwhile removes it, and a removal that fails is
        // retried by the next stop; after stopping, pinches create no service.
        let stopping = ScreenFixtureGate()
        transport.connecting = stopping
        transport.services[1].removeFailures = 1
        let created = Task { try await gestures.send(trackpadPinch(.began, sender: 0xB)) }
        await stopping.wait()
        await #expect(throws: RemoteScreenError.self) { try await gestures.stop() }
        stopping.resume()
        await #expect(throws: RemoteScreenError.self) { try await created.value }
        try await gestures.stop()
        await #expect(throws: RemoteScreenError.self) { try await gestures.send(trackpadPinch(.began, sender: 0xA)) }
        #expect(transport.services.map(\.sender) == [0xA, 0xA, 0, 0xB] && transport.services.map(\.reports) == [0, 1, 0, 0])
        #expect(transport.services.dropFirst().map(\.removes) == [2, 1, 1])
    }

    @Test func trackpadScrollsBecomeScrollReportsLikeTheirPinches() async throws {
        let runtime = ABIRuntime.shared
        let bindings = try await NativeTrackpadBindings(runtime: runtime)
        let translator = try bindings.makeTranslator()
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let scroll = try CoreDeviceHIDService.universalHIDType("ScrollReport", runtime: runtime)
        let reportID = try CoreDeviceHIDService.universalHIDType("ReportID", runtime: runtime)
        let abis: [NativeSwiftType: NativeType] = [report.type: report.abi, reportID: try .structure(named: reportID.name, fields: [.uint8])]
        let rawID = try reportID.resolveAndWait(.swift(.getter("rawValue", as: (() -> UInt8).self, valueABIs: abis, receiverABI: abis[reportID])))
        let readID = try report.type.resolveAndWait(.swift(.getter("reportID", as: (() -> NativeSwiftValue).self, valueABIs: abis, receiverABI: report.abi)))
        let scrollID = try unsafe rawID.unsafeInvoke(on: scroll.resolveAndWait(.swift(.staticGetter("reportID",
            as: (() -> NativeSwiftValue).self, valueABIs: abis))).unsafeInvoke())
        // Each step of a trackpad's scroll, through its momentum, and each event of a mouse wheel reaches the device as a
        // scroll report for the service of the Mac HID service that sent it, as each step of a pinch does as a scale report.
        for event in try [trackpadScroll(.began, delta: -12, sender: 0x1234), trackpadScroll(.changed, delta: -30, sender: 0x1234),
                          trackpadScroll(.ended, sender: 0x1234), trackpadScroll(nil, momentum: .begin, delta: -20, sender: 0x1234),
                          trackpadScroll(nil, momentum: .end, sender: 0x1234), trackpadScroll(nil, units: .line, delta: -3, sender: 0x1234)] {
            #expect(try bindings.lookup.sender(of: event) == 0x1234)
            let ids = try translator.reports(for: event).map { try unsafe rawID.unsafeInvoke(on: readID.unsafeInvoke(on: $0.value)) }
            #expect(ids == [scrollID], "phase \(event.phase.rawValue), momentum \(event.momentumPhase.rawValue)")
        }
    }

    @Test func trackpadTouchGesturesPanPinchAndReleaseWithoutReplayingMomentum() throws {
        var gestures = NativeTrackpadTouches()
        let initial = try trackpadScroll(.began, delta: -30, sender: 0xA, location: .zero)
        let location = initial.locationInWindow
        let transform = CGAffineTransform(a: 1 / 400, b: 0, c: 0, d: -1 / 600,
                                          tx: 0.25 - location.x / 400, ty: 0.65 + location.y / 600)
        #expect(gestures.events(for: try trackpadScroll(.began, delta: -1, sender: 0xA, location: .zero), transform: transform).isEmpty)
        #expect(gestures.end().isEmpty)
        let scroll = gestures.events(for: initial, transform: transform)
        let start = try #require(scroll.first?.first)
        let moved = try #require(scroll.last?.first)
        #expect(start.id == moved.id && moved.point.y < start.point.y)
        let longScroll = gestures.events(for: try trackpadScroll(.changed, delta: -600, sender: 0xA, location: .zero), transform: transform)
        #expect(longScroll.allSatisfy { $0.contains(where: \.isTouching) })
        #expect(longScroll.contains { $0.count == 2 && !$0[0].isTouching && $0[1].isTouching })
        #expect(longScroll.flatMap { $0 }.allSatisfy { (0...1).contains($0.point.x) && (0...1).contains($0.point.y) })
        let ended = gestures.events(for: try trackpadScroll(.ended, sender: 0xA, location: .zero), transform: transform)
        #expect(ended.count == 1 && ended[0].allSatisfy { !$0.isTouching })
        #expect(gestures.events(for: try trackpadScroll(nil, momentum: .begin, delta: -20, sender: 0xA, location: .zero), transform: transform).isEmpty)

        let zoomed = CGAffineTransform(a: 1 / 3200, b: 0, c: 0, d: -1 / 4800,
                                       tx: 0.25 - location.x / 3200, ty: 0.65 + location.y / 4800)
        let zoomedScroll = gestures.events(for: initial, transform: zoomed, renderScale: 8)
        let zoomedMoved = try #require(zoomedScroll.last?.first)
        #expect(abs(zoomedMoved.point.y - moved.point.y) < 0.0001)
        _ = gestures.end()

        // Starting near an edge must still carry a long scroll without a burst of tiny down/up contacts.
        let edge = CGAffineTransform(a: transform.a, b: 0, c: 0, d: transform.d,
                                     tx: transform.tx, ty: 0.01 + location.y / 600)
        let edgeScroll = gestures.events(for: try trackpadScroll(.began, delta: -600, sender: 0xA, location: .zero), transform: edge)
        #expect(edgeScroll.count < 25 && edgeScroll.allSatisfy { $0.contains(where: \.isTouching) })
        _ = gestures.end()

        let pinch = gestures.events(for: try trackpadPinch(.began, magnification: 0.2, sender: 0xA, location: .zero), transform: transform)
        let before = try #require(pinch.first)
        let after = try #require(pinch.last)
        #expect(before.count == 2 && after.count == 2)
        // Ending an earlier scroll cannot release the pinch that took over its contacts.
        #expect(gestures.events(for: try trackpadScroll(.changed, delta: -30, sender: 0xA), transform: transform).isEmpty)
        #expect(gestures.events(for: try trackpadScroll(.ended, sender: 0xA), transform: transform).isEmpty)
        #expect(after[1].point.x - after[0].point.x > before[1].point.x - before[0].point.x)
        let extended = try #require(gestures.events(for: try trackpadPinch(.changed, magnification: 20, sender: 0xA, location: .zero), transform: transform).last)
        let reversed = try #require(gestures.events(for: try trackpadPinch(.changed, magnification: -0.1, sender: 0xA, location: .zero), transform: transform).last)
        #expect(reversed[1].point.x - reversed[0].point.x < extended[1].point.x - extended[0].point.x)
        let releases = try #require(gestures.end().first)
        #expect(releases.count == 2 && releases.allSatisfy { !$0.isTouching })
        #expect(gestures.end().isEmpty)
        _ = gestures.events(for: initial, transform: transform)
        #expect(gestures.events(for: try trackpadPinch(.ended, sender: 0xA), transform: transform).isEmpty)
        #expect(!gestures.end().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aTrackpadStopWaitsForAcceptedContactsToBeReleased() async throws {
        let screen = ScreenFixtureTransport()
        let touchscreen = NativeDeviceScreenInput(input: screen)
        let trackpad = NativeDeviceTrackpad(touchscreen: touchscreen)
        let sending = ScreenFixtureGate()
        screen.holdingSend = sending
        let event = try trackpadScroll(.began, delta: -30, sender: nil, location: .zero)
        let location = event.locationInWindow
        let transform = CGAffineTransform(a: 1 / 400, b: 0, c: 0, d: -1 / 600,
                                          tx: 0.5 - location.x / 400, ty: 0.5 + location.y / 600)
        // Touch conversion also works for AppKit gesture steps without a physical HID sender.
        trackpad.handle(event, coordinateTransform: transform)
        defer { sending.resume() }
        try await sending.wait(timeout: .seconds(15))
        let stopping = Task { try await trackpad.stop() }
        sending.resume()
        try await stopping.value
        #expect(screen.deliveries == ["contacts", "contacts", "contacts"])
        #expect(screen.pressed.contacts.isEmpty)
        try await touchscreen.stop()
    }

    @Test func touchscreenTrackpadKeepsPhaselessWheelEventsOnTheNativeRoute() async throws {
        let native = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: .shared))
        let screen = ScreenFixtureTransport()
        let touchscreen = NativeDeviceScreenInput(input: screen)
        let trackpad = NativeDeviceTrackpad(gestures: NativeTrackpadGestures { native }, touchscreen: touchscreen)
        trackpad.handle(try trackpadScroll(nil, units: .line, delta: -3, sender: 0xA),
                        coordinateTransform: .init(scaleX: 1 / 400, y: 1 / 600))
        try await waitUntil { native.services.contains { !$0.sent.isEmpty } }
        try await trackpad.stop()
        #expect(native.services.contains { !$0.sent.isEmpty })
        #expect(screen.deliveries.isEmpty)
        try await touchscreen.stop()
    }

    @Test func touchscreenRejectsGestureTouchesWhileMouseIsDown() async throws {
        let native = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: .shared))
        let screen = ScreenFixtureTransport()
        let touchscreen = NativeDeviceScreenInput(input: screen)
        let trackpad = NativeDeviceTrackpad(gestures: NativeTrackpadGestures { native }, touchscreen: touchscreen)
        let connecting = ScreenFixtureGate()
        native.connecting = connecting
        let transform = CGAffineTransform(scaleX: 1 / 400, y: 1 / 600)
        trackpad.handle(try trackpadScroll(nil, units: .line, delta: -3, sender: 0xA), coordinateTransform: transform)
        await connecting.wait()

        touchscreen.sendTouch(at: CGPoint(x: 0.4, y: 0.6), secondPoint: nil, phase: .began, edge: .none)
        trackpad.handle(try trackpadScroll(.began, delta: -30, sender: 0xA), coordinateTransform: transform)
        touchscreen.sendContacts([NativeTouchContact(id: 1, point: CGPoint(x: 0.3, y: 0.5), isTouching: true)])
        touchscreen.sendContacts([NativeTouchContact(id: 1, point: CGPoint(x: 0.3, y: 0.5), isTouching: false)])
        touchscreen.sendTouch(at: CGPoint(x: 0.4, y: 0.6), secondPoint: nil, phase: .ended, edge: .none)
        // A second wheel sender can only be connected after the queued scroll was processed or rejected.
        trackpad.handle(try trackpadScroll(nil, units: .line, delta: -3, sender: 0xB), coordinateTransform: transform)
        native.connecting = nil
        connecting.resume()
        try await waitUntil { native.lookups.contains(0xB) }
        await touchscreen.waitForPendingInput()
        #expect(screen.deliveries == ["touch began", "touch ended"] && !touchscreen.hasPointerTouch)
        try await trackpad.stop()
        try await touchscreen.stop()
    }

    @Test func nativeTrackpadSendsEventsInOrderAndDropsThoseOfEndedGestures() async throws {
        let transport = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: .shared))
        let trackpad = NativeDeviceTrackpad(gestures: NativeTrackpadGestures { transport })
        var failures: [String] = []
        trackpad.onFailure = { failures.append($0.localizedDescription) }
        let onScreen = CGAffineTransform(scaleX: 1 / 400, y: 1 / 600)
        // A trackpad's first event waits for the device to create its service. The events after it wait too, instead of
        // creating another service or reaching the device first.
        let creating = ScreenFixtureGate()
        transport.connecting = creating
        for event in try [mouseMovement(sender: 0xA), trackpadScroll(.began, delta: -10, sender: 0xA), trackpadPinch(.began, sender: 0xA)] {
            trackpad.handle(event, coordinateTransform: onScreen)
        }
        await creating.wait()
        #expect(transport.lookups == [0xA] && transport.services.isEmpty)
        transport.connecting = nil
        creating.resume()

        // Ending the gestures, as losing focus does, while another trackpad's service is created ends those the services
        // hold and drops the events not yet sent. The service is kept for that trackpad's next gesture.
        let ending = ScreenFixtureGate()
        transport.connecting = ending
        trackpad.handle(try trackpadScroll(.began, delta: -10, sender: 0xB), coordinateTransform: onScreen)
        await ending.wait()
        #expect(transport.services.map(\.reports) == [3, 2])
        trackpad.handle(try trackpadPinch(.changed, magnification: 0.2, sender: 0xA), coordinateTransform: onScreen)
        trackpad.endGestures()
        #expect(transport.services.map(\.resets) == [1, 1])
        transport.connecting = nil
        ending.resume()
        trackpad.handle(try trackpadScroll(.began, delta: -10, sender: 0xB), coordinateTransform: onScreen)

        // A step that fails ends the gestures, so its remaining steps are dropped, and the failure is reported.
        try #require(transport.services.first).sendFailures = 1
        for event in try [trackpadPinch(.began, sender: 0xA), trackpadPinch(.changed, magnification: 0.2, sender: 0xA)] {
            trackpad.handle(event, coordinateTransform: onScreen)
        }
        // Stopping removes the services after the events before it; later events reach none.
        try await trackpad.stop()
        trackpad.handle(try trackpadPinch(.began, sender: 0xA), coordinateTransform: onScreen)
        #expect(transport.lookups == [0xA, 0, 0xB] && transport.services.map(\.sender) == [0xA, 0, 0xB])
        #expect(transport.services.map(\.reports) == [3, 4, 1] && failures == ["fixture stream failed"])
        #expect(transport.services.map(\.resets) == [3, 3, 2] && transport.services.map(\.removes) == [1, 1, 1])
    }

    @Test func nativeScreenInputSendsAcceptedTouchesAndButtonsInOrderBeforeItStops() async throws {
        let transport = ScreenFixtureTransport()
        let input = NativeDeviceScreenInput(input: transport)
        var failures: [String] = []
        input.onFailure = { failures.append($0.localizedDescription) }
        var results: [String?] = []
        // The first touch waits inside the transport. The touches and buttons accepted after it wait as well, rather
        // than reaching the device first, and a button's result reaches its caller.
        let sending = ScreenFixtureGate()
        transport.holdingSend = sending
        input.sendTouch(at: CGPoint(x: 0.5, y: 0.5), secondPoint: nil, phase: .began, edge: .bottom)
        input.sendTouch(at: CGPoint(x: 0.5, y: 0.4), secondPoint: CGPoint(x: 0.4, y: 0.4), phase: .moved, edge: .bottom)
        try input.sendButton(usagePage: 0x0c, usage: 0x40, state: .down) { results.append($0?.localizedDescription) }
        input.sendTouch(at: CGPoint(x: 0.5, y: 0.3), secondPoint: nil, phase: .ended, edge: .bottom)
        try input.sendButton(usagePage: 0x0c, usage: 0x40, state: .up) { results.append($0?.localizedDescription) }
        await sending.wait()
        // The next touch and button fail: the touch's failure is reported, the button's goes to its caller, and the
        // input after them is still sent.
        transport.sendFailures = 2

        // Stopping waits for the accepted input before it releases what the device holds. Input after it is not sent.
        let stopping = Task.immediate { try await input.stop() }
        input.sendTouch(at: CGPoint(x: 0.5, y: 0.5), secondPoint: nil, phase: .began, edge: .none)
        #expect(throws: RemoteScreenError.self) { try input.sendButton(usagePage: 0x0c, usage: 0x40, state: .down) { _ in } }
        #expect(transport.releases == 0)
        sending.resume()
        try await stopping.value
        #expect(transport.deliveries == ["touch began", "touch ended", "button up", "release"])
        #expect(failures == ["fixture stream failed"] && results == ["fixture stream failed", nil])
        #expect(transport.closed)
    }

    @Test func aTapIsATouchThatBeginsAndEndsAndItsFailureReachesItsCaller() async throws {
        let transport = ScreenFixtureTransport()
        let input = NativeDeviceScreenInput(input: transport)
        try await input.tap(at: CGPoint(x: 0.5, y: 0.4))
        #expect(transport.deliveries == ["touch began", "touch ended"])
        transport.sendFailures = 1
        await #expect(throws: ScreenFixtureError.self) { try await input.tap(at: CGPoint(x: 0.5, y: 0.4)) }
        try await input.stop()
    }

    @Test func theAppsTypingGoesToAKeyboardOfItsOwnAndHoldsShiftOnlyForTheKeysThatNeedIt() async throws {
        let transport = KeyboardFixtureTransport()
        let keyboard = NativeDeviceKeyboard(transport: transport)
        // A Mac keyboard that sent input last takes the window's synthesized keys, with its own layout.
        let pressed = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
            windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        transport.senders[ObjectIdentifier(pressed)] = 0xA
        keyboard.handle(pressed)

        try await keyboard.type([TypedKey(keyCode: 0), TypedKey(keyCode: 11, shift: true),
                                 TypedKey(keyCode: 18, shift: true), TypedKey(keyCode: 36)])
        #expect(transport.keyboards.map(\.sender) == [0xA, nil])
        let typing = try #require(transport.keyboards.last)
        let typed = typing.events.map { event in
            switch event.type {
            case .keyDown: "down \(event.keyCode)"
            case .keyUp: "up \(event.keyCode)"
            default: event.modifierFlags.contains(.shift) ? "shift" : "no shift"
            }
        }
        #expect(typed == ["down 0", "up 0", "shift", "down 11", "up 11", "down 18", "up 18", "no shift", "down 36", "up 36"])

        // A key that cannot be sent ends the typing, and removing the keyboard's service releases what it held.
        typing.sendFailures = 1
        await #expect(throws: ScreenFixtureError.self) { try await keyboard.type([TypedKey(keyCode: 0)]) }
        #expect(typing.stops == 1)
        // The guest counts the typing's keyboard as a hardware keyboard, so it goes with the others.
        try await keyboard.type([TypedKey(keyCode: 0)])
        try await keyboard.removeServices()
        #expect(transport.keyboards.map(\.stops) == [1, 1, 1])
    }

    @Test(.timeLimit(.minutes(1)))
    func guestScreenInputSendsTouchesAndUniversalHIDButtonsAndReleasesWhatTheyHold() async throws {
        let runtime = ABIRuntime.shared
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: runtime)
        let input = try await NativeDeviceScreenInput.connect(guest: SimulatorGuestHID(codec: codec, connect: peers.connect))
        let digitizer = try #require(CoreDeviceScreenInput.features[.digitizer])
        let button = CoreDeviceScreenInput.universalHIDFeature
        let wire = try UniversalHIDFixtureMessages(runtime: runtime)
        peers.reply = { _, reply in try wire.create(reply, id: 7) }
        #expect(peers.lookUps == [digitizer])
        var results: [String?] = []
        input.sendTouch(at: CGPoint(x: 0.25, y: 0.5), secondPoint: nil, phase: .began, edge: .left)
        input.sendTouch(at: CGPoint(x: 0.25, y: 0.4), secondPoint: CGPoint(x: 0.75, y: 0.6), phase: .moved, edge: .left)
        try input.sendButton(usagePage: 0x0c, usage: 0x40, state: .down) { results.append($0?.localizedDescription) }
        try await input.stop()
        let touches = await peers.messages(to: digitizer, count: 3)
        let buttons = await peers.messages(to: button, count: 5)
        withExtendedLifetime(input) {}

        // Each service receives CoreDevice's events in order. Stopping ends the held touch where it last was and
        // releases the held button.
        let events = try IndigoFixtureEvents(runtime: runtime)
        let moved = (CGPoint(x: 0.25, y: 0.4), CGPoint(x: 0.75, y: 0.6))
        let expectedTouches = try [
            events.touch(CGPoint(x: 0.25, y: 0.5), nil, "start", edge: "left"),
            events.touch(moved.0, moved.1, "position", edge: "left"),
            events.touch(moved.0, moved.1, "end", edge: "left"),
        ].map { try codec.message(.digitizerEvent, to: digitizer, payload: $0) }
        let descriptor = try await CoreDeviceHIDService.mainScreenButtonsDescriptor(runtime: runtime)
        let expectedButtons = try [
            await wire.createService(descriptor),
            wire.send(Data([0x81, 0x0c, 0, 0x40, 0, 1]), to: 7),
            wire.send(Data([0x81, 0x0c, 0, 0x40, 0, 0]), to: 7),
            wire.request("resetGestureState", service: 7), wire.request("removeService", service: 7)]
            .map { try codec.message(.request, to: button, payload: $0) }
        #expect(touches.count == 3 && zip(touches, expectedTouches).allSatisfy { xpc_equal($0, $1) })
        #expect(buttons.count == 5 && zip(buttons, expectedButtons).allSatisfy { xpc_equal($0, $1) })
        #expect(results == [nil])
    }

    @Test(.timeLimit(.minutes(1)))
    func guestTrackpadAndMouseTouchesArriveThroughOneOrderedConnection() async throws {
        let runtime = ABIRuntime.shared
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: runtime)
        let wire = try UniversalHIDFixtureMessages(runtime: runtime)
        peers.reply = { _, reply in try wire.create(reply, id: 7) }
        let input = try await GuestScreenInput(guest: SimulatorGuestHID(codec: codec, connect: peers.connect), contactIdentities: true)
        let down = NativeTouchContact(id: 2, point: CGPoint(x: 0.4, y: 0.3), isTouching: true)
        var up = down
        up.isTouching = false
        try await input.send(.contacts([down]))
        try await input.send(.contacts([up]))
        let point = CGPoint(x: 0.5, y: 0.8)
        try await input.send(.touch(point, nil, .began, .bottom))
        let second = CGPoint(x: 0.7, y: 0.4)
        try await input.send(.touch(point, second, .moved, .bottom))
        try await input.send(.touch(point, nil, .moved, .bottom))
        try await input.stop()

        let universalHID = CoreDeviceScreenInput.universalHIDFeature
        let received = await peers.messages(to: universalHID, count: 9)
        #expect(peers.lookUps == [universalHID])
        let idType = try await runtime.resolve(.swift(.type("CoreDevice.HIDServiceID")))
        let id = try await unsafe idType.resolve(.swift(.staticGetter("mainTouchscreen", as: (() -> NativeSwiftValue).self,
            valueABIs: [idType: try .opaque(named: idType.name)]))).unsafeInvoke()
        let reports = try await CoreDeviceDigitizerReports(runtime: runtime)
        let frames = try [reports.make(contacts: [down]), reports.make(contacts: [up]),
                          reports.make(point: point, second: nil, phase: .began, edge: .bottom),
                          reports.make(point: point, second: second, phase: .moved, edge: .bottom),
                          reports.make(contacts: [NativeTouchContact(id: 1, point: point, isTouching: true),
                                                  NativeTouchContact(id: 2, point: second, isTouching: false)], edge: .bottom),
                          reports.make(point: point, second: nil, phase: .ended, edge: .bottom)]
        let expected = try frames.map { try codec.message(.request, to: universalHID, payload: codec.send($0, to: id)) }
        #expect(zip(received.dropFirst().prefix(expected.count), expected).allSatisfy { xpc_equal($0, $1) })
    }

    @Test(.timeLimit(.minutes(1)))
    func guestButtonsConnectToTheirServiceAtAPressAndConnectAgainWithoutResendingAfterTheConnectionEnds() async throws {
        let runtime = ABIRuntime.shared
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: runtime)
        let button = CoreDeviceScreenInput.universalHIDFeature
        let wire = try UniversalHIDFixtureMessages(runtime: runtime)
        peers.reply = { _, reply in try wire.create(reply, id: 7) }
        var lookUpFailures = 1
        let input = GuestButtonInput {
            SimulatorGuestHID(codec: codec) { name in
                if lookUpFailures > 0 {
                    lookUpFailures -= 1
                    throw RemoteScreenError.unavailable("fixture-lookup", "The guest is not booted.")
                }
                return try peers.connect(name)
            }
        }
        let home = (page: 0x0c, usage: 0x40), lock = (page: 0x0c, usage: 0x30)

        // The press that could not connect receives the guest's error. The press after it tries again.
        await #expect(throws: RemoteScreenError.unavailable("fixture-lookup", "The guest is not booted.")) {
            try await input.send(.button(home.page, home.usage, .down))
        }
        #expect(peers.lookUps.isEmpty)
        try await input.send(.button(home.page, home.usage, .down))
        #expect(peers.lookUps == [button])
        _ = await peers.messages(to: button, count: 2)

        // Once the guest ends the connection, a press connects again and sends only itself.
        peers.endConnections()
        while peers.lookUps.count < 2 {
            try await input.send(.button(home.page, home.usage, .up))
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(peers.lookUps == [button, button])

        // Stopping releases what the guest holds and sends it before the connection goes.
        try await input.send(.button(lock.page, lock.usage, .down))
        try await input.stop()
        let received = await peers.messages(to: button, count: 8)
        let descriptor = try await CoreDeviceHIDService.mainScreenButtonsDescriptor(runtime: runtime)
        let create = try await wire.createService(descriptor)
        let expected = try [
            create, wire.send(Data([0x81, 0x0c, 0, 0x40, 0, 1]), to: 7),
            create, wire.send(Data([0x81, 0x0c, 0, 0x40, 0, 0]), to: 7),
            wire.send(Data([0x81, 0x0c, 0, 0x30, 0, 1]), to: 7),
            wire.send(Data([0x81, 0x0c, 0, 0x30, 0, 0]), to: 7),
            wire.request("resetGestureState", service: 7), wire.request("removeService", service: 7)]
            .map { try codec.message(.request, to: button, payload: $0) }
        #expect(received.count == 8 && zip(received, expected).allSatisfy { xpc_equal($0, $1) })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func guestTouchesReconnectAfterTheDigitizerConnectionEnds(contactIdentities: Bool) async throws {
        let runtime = ABIRuntime.shared
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: runtime)
        let wire = try UniversalHIDFixtureMessages(runtime: runtime)
        peers.reply = { _, reply in try wire.create(reply, id: 7) }
        let input = try await GuestScreenInput(guest: SimulatorGuestHID(codec: codec, connect: peers.connect),
                                               contactIdentities: contactIdentities)
        let feature = try #require(peers.lookUps.first)
        let initialCount = contactIdentities ? 2 : 1
        let oldPoint = CGPoint(x: 0.2, y: 0.2)
        try await input.send(.touch(oldPoint, CGPoint(x: 0.4, y: 0.4), .began, .none))
        _ = await peers.messages(to: feature, count: initialCount)
        peers.endConnections()

        let point = CGPoint(x: 0.5, y: 0.6)
        // XPC delivers the connection error asynchronously.
        try await waitUntil {
            try? await input.send(.touch(point, nil, .began, .none))
            return peers.lookUps.count == 2
        }
        let messages = await peers.messages(to: feature, count: initialCount * 2)
        let expected: xpc_object_t
        if contactIdentities {
            let idType = try await runtime.resolve(.swift(.type("CoreDevice.HIDServiceID")))
            let id = try await unsafe idType.resolve(.swift(.staticGetter("mainTouchscreen", as: (() -> NativeSwiftValue).self,
                valueABIs: [idType: try .opaque(named: idType.name)]))).unsafeInvoke()
            let reports = try await CoreDeviceDigitizerReports(runtime: runtime)
            let report = try reports.make(point: point, second: nil, phase: .began, edge: .none)
            expected = try codec.message(.request, to: feature, payload: codec.send(report, to: id))
        } else {
            let events = try IndigoFixtureEvents(runtime: runtime)
            expected = try codec.message(.digitizerEvent, to: feature, payload: events.touch(point, nil, "start", edge: "none"))
        }
        #expect(peers.lookUps == [feature, feature])
        #expect(xpc_equal(messages[initialCount * 2 - 1], expected))
        try await input.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func guestTrackpadRecreatesItsCachedServiceAfterTheConnectionEnds() async throws {
        let runtime = ABIRuntime.shared
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: runtime)
        let wire = try UniversalHIDFixtureMessages(runtime: runtime)
        let feature = CoreDeviceScreenInput.universalHIDFeature
        peers.reply = { [unowned peers] _, reply in try wire.create(reply, id: peers.lookUps.count == 1 ? 7 : 8) }
        let trackpad = try await NativeDeviceTrackpad.connect(guest: SimulatorGuestHID(codec: codec, connect: peers.connect))
        let movement = try mouseMovement(sender: nil)
        let transform = CGAffineTransform(scaleX: 1 / 400, y: 1 / 600)
        let bindings = try await NativeTrackpadBindings(runtime: runtime)
        let translator = try bindings.makeTranslator()
        let reports = try translator.reports(for: movement, coordinateTransform: transform)
        try #require(!reports.isEmpty)
        trackpad.handle(movement, coordinateTransform: transform)
        _ = await peers.messages(to: feature, count: 1 + reports.count)
        peers.endConnections()

        try await waitUntil {
            trackpad.handle(movement, coordinateTransform: transform)
            return peers.lookUps.count == 2
        }
        let expected = try reports.map { try codec.message(.request, to: feature, payload: wire.send($0.value, to: 8)) }
        let messages = await peers.messages(to: feature, count: 2 * (1 + expected.count))
        #expect(peers.lookUps == [feature, feature])
        #expect(zip(messages.dropFirst(2 + expected.count), expected).allSatisfy { xpc_equal($0, $1) })
        try await trackpad.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func guestKeyboardCreatesItsServiceWithCoreDevicesRequestsAndRetriesOneThatTheGuestRefused() async throws {
        let runtime = ABIRuntime.shared
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: runtime)
        let wire = try UniversalHIDFixtureMessages(runtime: runtime)
        // The guest refuses the first service with its own error and then creates service 7.
        let refusal = NSError(domain: "dev.lynnswap.NeoSimulator.fixture", code: 5)
        var refusals = 1
        peers.reply = { _, reply in
            if refusals > 0 { refusals -= 1; try wire.refuse(reply, with: refusal) } else { try wire.create(reply, id: 7) }
        }
        let keyboard = try await NativeDeviceKeyboard.connect(guest: SimulatorGuestHID(codec: codec, connect: peers.connect))
        let universalHID = CoreDeviceScreenInput.universalHIDFeature
        #expect(peers.lookUps == [universalHID])
        var failures: [NSError] = []
        keyboard.onFailure = { failures.append($0 as NSError) }
        let keys = try [NSEvent.EventType.keyDown, .keyUp].map { type in
            try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        }
        for key in keys { keyboard.handle(key) }
        // Removing the services waits for the keys' reports.
        try await keyboard.removeServices()

        // The guest's error reaches the keyboard's failures as the guest sent it. The key-up creates the main keyboard's
        // service again and sends its reports there, and removal resets and removes that service.
        #expect(failures.map(\.domain) == [refusal.domain] && failures.map(\.code) == [refusal.code])
        let bindings = try await NativeKeyboardBindings(runtime: runtime)
        let translator = try bindings.makeTranslator()
        _ = try translator.reports(for: keys[0])
        var requests: [NativeSwiftValue] = []
        for _ in 0..<2 { requests.append(try await wire.createService(bindings.mainKeyboardDescriptor())) }
        requests += try translator.reports(for: keys[1]).map { try wire.send($0.value, to: 7) }
        requests += try [wire.request("resetGestureState", service: 7), wire.request("removeService", service: 7)]
        let expected = try requests.map { try codec.message(.request, to: universalHID, payload: $0) }
        let messages = await peers.messages(to: universalHID, count: expected.count)
        withExtendedLifetime(keyboard) {}
        #expect(messages.count == expected.count && zip(messages, expected).allSatisfy { xpc_equal($0, $1) })
    }

    @Test(.timeLimit(.minutes(1)))
    func guestKeyboardReconnectsOnTheNextPressAfterServiceCreationTimesOut() async throws {
        let runtime = ABIRuntime.shared
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: runtime)
        let wire = try UniversalHIDFixtureMessages(runtime: runtime)
        let universalHID = CoreDeviceScreenInput.universalHIDFeature
        let keyboard = try await NativeDeviceKeyboard.connect(guest: SimulatorGuestHID(codec: codec, connect: peers.connect))
        let firstPress = try CoreDeviceEventReports.sampleKey(.keyDown)
        let nextPress = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 2,
            windowNumber: 0, context: nil, characters: "b", charactersIgnoringModifiers: "b", isARepeat: false,
            keyCode: UInt16(kVK_ANSI_B)))

        peers.holdsReplies = true
        let failure: any Error = await withCheckedContinuation { completion in
            keyboard.onFailure = { completion.resume(returning: $0) }
            keyboard.handle(firstPress)
        }
        #expect((failure as? DeviceIOError)?.identifier == "guest-service-timeout")

        peers.holdsReplies = false
        peers.reply = { _, reply in try wire.create(reply, id: 7) }
        keyboard.onFailure = { Issue.record($0) }
        keyboard.handle(nextPress)
        try await keyboard.removeServices()
        try #require(peers.lookUps == [universalHID, universalHID])

        let bindings = try await NativeKeyboardBindings(runtime: runtime)
        let translator = try bindings.makeTranslator()
        let reports = try translator.reports(for: nextPress)
        try #require(!reports.isEmpty)
        let expected = try reports.map { try codec.message(.request, to: universalHID, payload: wire.send($0.value, to: 7)) }
        // Two create requests precede the next press's reports.
        let messages = await peers.messages(to: universalHID, count: 2 + expected.count)
        let sent = messages.dropFirst(2).prefix(expected.count)
        #expect(zip(sent, expected).allSatisfy { xpc_equal($0, $1) })
        withExtendedLifetime(keyboard) {}
    }

    /// The guest's route through its own ports, on a device's real channel. A lookup that the channel holds fails the
    /// attempt, a retry meanwhile is refused unsent, and the channel saying the call returned starts the one attempt that connects.
    @Test(.timeLimit(.minutes(1)))
    func aHeldLookUpFailsTheRouteWithoutBeingSentAgainAndTheChannelsRecoveryConnectsIt() async throws {
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: .shared)
        let channel = SimulatorDeviceChannel(scope: .device(DeviceAddress(identifier: UUID().uuidString, deviceSetPath: nil)))
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        let calls = Mutex(0)
        let guest = SimulatorGuestHID(codec: codec) { name in
            // The first call blocks, as a guest that stopped answering blocks the device's lookup.
            try await channel.read("look up \(name)", limit: .milliseconds(50)) {
                if calls.withLock({ $0 += 1; return $0 }) == 1 { held.wait() }
            }
            return try peers.connect(name)
        }
        let services = DeviceOptionalServices()
        var activated = 0
        let activation = NativeInputActivation(services: services, connect: {
            NativeInputServices(keyboard: try await NativeDeviceKeyboard.connect(guest: guest),
                                trackpad: try await NativeDeviceTrackpad.connect(guest: guest))
        }, activate: { _ in activated += 1 }, healthChanges: { channel.healthChanges() })
        defer { activation.cancel() }
        func failure() -> DeviceOperationFailure? { services.input.failure as? DeviceOperationFailure }

        activation.start()
        try await waitUntil { failure() != nil }
        let universalHID = CoreDeviceScreenInput.universalHIDFeature
        #expect(failure() == .noAnswer(operation: "look up \(universalHID)", limit: .milliseconds(50)))
        #expect(peers.lookUps.isEmpty)

        services.retryInput()
        try await waitUntil { !(failure() == nil || failure() == .noAnswer(operation: "look up \(universalHID)", limit: .milliseconds(50))) }
        #expect(failure() == .notSent(operation: "look up \(universalHID)", heldBy: "look up \(universalHID)"))
        #expect(calls.withLock { $0 } == 1 && peers.lookUps.isEmpty && activated == 0)

        held.signal()
        try await waitUntil { activated != 0 }
        #expect(calls.withLock { $0 } == 3)
        #expect(peers.lookUps == [universalHID, universalHID])
    }

    /// What connected but no display took up belongs to nobody else, so it stops through its own ports however late it
    /// answered. What could not stop is retried by the connection's stop, and the attempt never starts again.
    @Test(.timeLimit(.minutes(1)))
    func inputThatNoDisplayTookUpStopsThroughItsOwnPorts() async throws {
        let transport = KeyboardFixtureTransport()
        let keyboard = NativeDeviceKeyboard(transport: transport)
        keyboard.handle(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
            context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)))
        let service = try #require(transport.keyboards.first)
        service.stopFailures = 1
        var answer: CheckedContinuation<NativeInputServices?, any Error>?
        var connects = 0
        var activated = 0
        let services = DeviceOptionalServices()
        let activation = NativeInputActivation(services: services, connect: {
            connects += 1
            return try await withCheckedThrowingContinuation { answer = $0 }
        }, activate: { _ in activated += 1 })
        activation.start()
        try await waitUntil { answer != nil }

        activation.cancel()
        #expect(await !activation.ends(before: ContinuousClock.now))
        let late: NativeInputServices? = NativeInputServices(keyboard: keyboard)
        answer?.resume(returning: late)
        #expect(await activation.ends(before: ContinuousClock.now + .seconds(30)))
        #expect(activated == 0 && service.stops == 1)
        activation.start()
        #expect(connects == 1)

        try await activation.stopUnactivated()
        #expect(service.stops == 2)
        try await activation.stopUnactivated()
        #expect(service.stops == 2)

        // A display that could not take them up leaves them here too, and that is the route's failure.
        let refused = NativeDeviceKeyboard(transport: KeyboardFixtureTransport())
        let display = NSObject()
        let refusing = DeviceOptionalServices()
        let failing = NativeInputActivation(services: refusing, connect: { NativeInputServices(keyboard: refused) },
                                            activate: { _ in throw ScreenFixtureError.stream })
        failing.start()
        try await waitUntil { refusing.input.failure != nil }
        refused.setEnabled(true, for: display)
        #expect(!refused.isEnabled(for: display))
    }

    @Test(.timeLimit(.minutes(1)))
    func guestOrientationReadsAndRotatesWithoutCoreDeviceDiscoveryAndPreservesGuestErrors() async throws {
        let peers = GuestHIDPeerFixture()
        let codec = try await GuestHIDCodec(runtime: .shared)
        let errors = try UniversalHIDFixtureMessages(runtime: .shared)
        let refusal = NSError(domain: "dev.lynnswap.NeoSimulator.fixture", code: 7)
        var physical = "unknown", nonFlat = "portrait"
        peers.reply = { message, reply in
            let payload = try #require(xpc_dictionary_get_value(message, "payload"))
            if let rotation = xpc_dictionary_get_value(payload, "rotate") {
                #expect(xpc_dictionary_get_string(rotation, "_0").map { String(cString: $0) } == "right")
                physical = "landscapeRight"
                nonFlat = physical
            } else if let change = xpc_dictionary_get_value(payload, "changeOrientation") {
                physical = try #require(xpc_dictionary_get_string(change, "_0").map { String(cString: $0) })
                if physical != "faceUp" { nonFlat = physical }
            } else {
                #expect(xpc_dictionary_get_value(payload, "currentOrientation") != nil)
            }
            xpc_dictionary_set_string(reply, "currentDeviceOrientation", physical)
            xpc_dictionary_set_string(reply, "currentDeviceNonFlatOrientation", nonFlat)
            xpc_dictionary_set_bool(reply, "currentDeviceOrientationLocked", false)
        }
        let orientation = try await GuestDeviceOrientation(guest: SimulatorGuestHID(codec: codec, connect: peers.connect))
        let initial = try OrientationReading(await orientation.read())
        #expect(initial.physical == .portrait && initial.displayAngle == 0)
        let rotated = try OrientationReading(await orientation.rotate(left: false))
        #expect(rotated.physical == .landscapeRight && rotated.displayAngle == -90)
        let flat = try OrientationReading(await orientation.set(named: "faceUp"))
        #expect(flat.physical == .faceUp && flat.displayAngle == -90)
        peers.reply = { _, reply in try errors.refuse(reply, with: refusal) }
        await #expect { try await orientation.set(named: "portrait") } throws: { ($0 as NSError) == refusal }
        #expect(peers.lookUps == [GuestDeviceOrientation.feature])
    }

    @Test(.timeLimit(.minutes(1)))
    func guestOrientationReportsAServiceThatNeverReplies() async throws {
        let peers = GuestHIDPeerFixture()
        peers.holdsReplies = true
        let guest = SimulatorGuestHID(codec: try await GuestHIDCodec(runtime: .shared), connect: peers.connect)
        let orientation = try await GuestDeviceOrientation(guest: guest, timeout: .milliseconds(50))
        await #expect { try await orientation.read() } throws: { $0.localizedDescription.contains("timed out") }
        peers.holdsReplies = false
        peers.reply = { _, reply in
            xpc_dictionary_set_string(reply, "currentDeviceOrientation", "portrait")
            xpc_dictionary_set_string(reply, "currentDeviceNonFlatOrientation", "portrait")
            xpc_dictionary_set_bool(reply, "currentDeviceOrientationLocked", false)
        }
        #expect(try await orientation.read().physical == "portrait")
        #expect(peers.lookUps == [GuestDeviceOrientation.feature, GuestDeviceOrientation.feature])
    }

    @Test(.timeLimit(.minutes(1)))
    func simulatorColorFiltersEnableChangeAndDisableThroughTheInstalledNativeCodecs() async throws {
        let peers = GuestHIDPeerFixture()
        let guest = SimulatorGuestHID(codec: try await GuestHIDCodec(runtime: .shared), connect: peers.connect)
        let settings = GuestSettingsActions(guest: guest, identifier: "simulator-not-in-coredevice")
        var current = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(current, "enabled", false)
        peers.reply = { message, reply in
            let action = try #require(xpc_dictionary_get_string(message, "CoreDevice.actionIdentifier").map { String(cString: $0) })
            let output = xpc_dictionary_create(nil, nil, 0)
            if action == "com.apple.coredevice.action.getcolorfilter" {
                xpc_dictionary_set_value(output, "colorFilter", current)
            } else {
                #expect(action == "com.apple.coredevice.action.setcolorfilter")
                let input = try #require(xpc_dictionary_get_value(message, "CoreDevice.input"))
                current = try #require(xpc_dictionary_get_value(input, "colorFilter"))
            }
            xpc_dictionary_set_value(reply, "CoreDevice.output", output)
        }
        let changes: [(SimulatorColorFilter, Double?, Double?)] = [
            (.protanopia, 0.75, 0.75), (.deuteranopia, nil, 0.75), (.tritanopia, nil, 0.75),
            (.grayscale, nil, nil), (.none, nil, nil),
        ]
        for (filter, intensity, expectedIntensity) in changes {
            let name: String?
            if filter == .none { name = nil }
            else {
                let native = try await settings.namedValue("DeviceColorFilter.FilterType", member: filter.rawValue)
                name = try #require((native as? [String: Any])?["name"] as? String)
            }
            try await settings.setColorFilter(named: filter == .none ? nil : filter.rawValue,
                                              takesIntensity: filter != .none && filter != .grayscale, intensity: intensity)
            let read = try await settings.get("GetColorFilterActionDeclaration")["colorFilter"]
            #expect(read?["enabled"]?.boolean == (filter != .none))
            #expect(read?["filterType"]?["name"]?.string == name)
            #expect(read?["intensity"] == expectedIntensity.map(DeviceInspectorValue.number))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func simulatorAppearanceConstantsUseTheInstalledNativeValueABI() async throws {
        let peers = GuestHIDPeerFixture()
        let guest = SimulatorGuestHID(codec: try await GuestHIDCodec(runtime: .shared), connect: peers.connect)
        let settings = GuestSettingsActions(guest: guest, identifier: "simulator-not-in-coredevice")
        let appearance = try await settings.namedValue("DeviceLookAndFeel", member: "clearLiquidGlass")
        let filter = try await settings.namedValue("DeviceColorFilter.FilterType", member: "grayscale")
        let appearanceName = try #require((appearance as? [String: Any])?["name"] as? String)
        let filterName = try #require((filter as? [String: Any])?["name"] as? String)
        #expect(!appearanceName.isEmpty && !filterName.isEmpty)
        peers.reply = { message, reply in
            let input = try #require(xpc_dictionary_get_value(message, "CoreDevice.input"))
            let look = try #require(xpc_dictionary_get_value(input, "lookAndFeel"))
            #expect(xpc_dictionary_get_string(look, "name").map { String(cString: $0) } == appearanceName)
            xpc_dictionary_set_value(reply, "CoreDevice.output", xpc_dictionary_create(nil, nil, 0))
        }
        try await settings.set("SetDeviceLookAndFeelActionDeclaration", input: ["lookAndFeel": appearance])
        peers.reply = { message, reply in
            let name = try #require(xpc_dictionary_get_string(message, "CoreDevice.actionIdentifier").map { String(cString: $0) })
            let look = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(look, "name", appearanceName)
            let output = xpc_dictionary_create(nil, nil, 0)
            if name == "com.apple.coredevice.action.getdevicelookandfeel" {
                xpc_dictionary_set_value(output, "lookAndFeel", look)
            } else {
                #expect(name == "com.apple.coredevice.action.getsupportedlooksandfeels")
                let choices = xpc_array_create(nil, 0)
                xpc_array_append_value(choices, look)
                xpc_dictionary_set_value(output, "looksAndFeels", choices)
            }
            xpc_dictionary_set_value(reply, "CoreDevice.output", output)
        }
        #expect(try await settings.get("GetDeviceLookAndFeelActionDeclaration")["lookAndFeel"]?["name"]?.string == appearanceName)
        #expect(try await settings.get("GetSupportedLooksAndFeelsActionDeclaration")["looksAndFeels"]?.array
            == [.object(["name": .string(appearanceName)])])
    }

    @Test(.timeLimit(.minutes(1)))
    func simulatorAppearanceAndVoiceOverActionsUseInstalledNativeCodecs() async throws {
        let peers = GuestHIDPeerFixture()
        let guest = SimulatorGuestHID(codec: try await GuestHIDCodec(runtime: .shared), connect: peers.connect)
        let settings = GuestSettingsActions(guest: guest, identifier: "simulator-not-in-coredevice")
        let cases: [(String, String, Bool?)] = [
            ("ReduceMotion", "reduceMotion", true), ("ShowBorders", "showBorders", true),
            ("ReduceTransparency", "reduceTransparency", false), ("VoiceOver", "voiceOverConfiguration", true),
            ("LiquidGlassConfiguration", "configuration", nil),
        ]
        for (declaration, key, enabled) in cases {
            peers.reply = { message, reply in
                #expect(xpc_dictionary_get_string(message, "CoreDevice.deviceIdentifier").map { String(cString: $0) }
                    == "simulator-not-in-coredevice")
                let action = try #require(xpc_dictionary_get_string(message, "CoreDevice.actionIdentifier").map { String(cString: $0) })
                let output = xpc_dictionary_create(nil, nil, 0)
                if action == "com.apple.coredevice.action.get" + declaration.lowercased() {
                    let configuration = xpc_dictionary_create(nil, nil, 0)
                    if let enabled { xpc_dictionary_set_bool(configuration, "enabled", enabled) }
                    else { xpc_dictionary_set_double(configuration, "opacity", 0.5) }
                    xpc_dictionary_set_value(output, key, configuration)
                } else {
                    #expect(action == "com.apple.coredevice.action.set" + declaration.lowercased())
                    let input = try #require(xpc_dictionary_get_value(message, "CoreDevice.input"))
                    let configuration = try #require(xpc_dictionary_get_value(input, key))
                    if let enabled { #expect(xpc_dictionary_get_bool(configuration, "enabled") == enabled) }
                    else { #expect(xpc_dictionary_get_double(configuration, "opacity") == 0.5) }
                }
                xpc_dictionary_set_value(reply, "CoreDevice.output", output)
            }
            let value = try await settings.get("Get" + declaration + "ActionDeclaration")[key]
            let input: [String: Any]
            if let enabled {
                #expect(value?["enabled"]?.boolean == enabled)
                input = ["enabled": enabled]
            } else {
                #expect(value?["opacity"] == .number(0.5))
                input = ["opacity": 0.5]
            }
            try await settings.set("Set" + declaration + "ActionDeclaration", input: [key: input])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func simulatorSettingsReachTheGuestWithoutCoreDeviceDiscoveryAndKeepProviderFailures() async throws {
        let peers = GuestHIDPeerFixture()
        let guest = SimulatorGuestHID(codec: try await GuestHIDCodec(runtime: .shared), connect: peers.connect)
        let settings = GuestSettingsActions(guest: guest, identifier: "simulator-not-in-coredevice")
        var actions: [String] = []
        peers.reply = { message, reply in
            #expect(xpc_dictionary_get_string(message, "CoreDevice.deviceIdentifier").map { String(cString: $0) }
                    == "simulator-not-in-coredevice")
            let action = try #require(xpc_dictionary_get_string(message, "CoreDevice.actionIdentifier").map { String(cString: $0) })
            actions.append(action)
            let output = xpc_dictionary_create(nil, nil, 0)
            if action == "com.apple.coredevice.action.getreducemotion" {
                let motion = xpc_dictionary_create(nil, nil, 0)
                xpc_dictionary_set_bool(motion, "enabled", true)
                xpc_dictionary_set_value(output, "reduceMotion", motion)
            } else {
                let input = try #require(xpc_dictionary_get_value(message, "CoreDevice.input"))
                let motion = try #require(xpc_dictionary_get_value(input, "reduceMotion"))
                #expect(!xpc_dictionary_get_bool(motion, "enabled"))
            }
            xpc_dictionary_set_value(reply, "CoreDevice.output", output)
        }
        let value = try await settings.get("GetReduceMotionActionDeclaration")
        #expect(value["reduceMotion"]?["enabled"]?.boolean == true)
        try await settings.set("SetReduceMotionActionDeclaration", input: ["reduceMotion": ["enabled": false]])
        #expect(actions == ["com.apple.coredevice.action.getreducemotion", "com.apple.coredevice.action.setreducemotion"])
        #expect(peers.lookUps == ["com.apple.coredevice.feature.customizeappearancesettings"])
        peers.reply = { _, reply in
            let error = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(error, "domain", "fixture-provider")
            xpc_dictionary_set_int64(error, "code", 17)
            xpc_dictionary_set_value(reply, "CoreDevice.error", error)
        }
        await #expect { try await settings.get("GetReduceMotionActionDeclaration") } throws: {
            let error = $0 as NSError
            return error.domain == "fixture-provider" && error.code == 17
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func unsupportedSimulatorSettingsHaveNoValueWhileProviderFailuresStillThrow() async throws {
        let peers = GuestHIDPeerFixture()
        let guest = SimulatorGuestHID(codec: try await GuestHIDCodec(runtime: .shared), connect: peers.connect)
        let settings = GuestSettingsActions(guest: guest, identifier: "simulator-not-in-coredevice")
        let type = try await ABIRuntime.shared.resolve(.swift(.type("CoreDevice.CoreDeviceError")))
        let getter = try await type.resolve(.swift(.staticGetter("liquidGlassNotSupported", as: (() -> NativeSwiftValue).self,
            valueABIs: [type: try .opaque(named: type.name)])))
        let native = try #require(try unsafe getter.unsafeInvoke().withCopy { $0 as? any Error }) as NSError
        for (version, declaration, code) in [
            (UInt32(26), "GetDeviceLookAndFeelActionDeclaration", 21046),
            (26, "GetLiquidGlassConfigurationActionDeclaration", 21035),
            (27, "GetLiquidGlassConfigurationActionDeclaration", native.code),
        ] {
            peers.reply = { _, reply in
                let error = xpc_dictionary_create(nil, nil, 0)
                xpc_dictionary_set_string(error, "domain", "com.apple.dt.CoreDeviceError")
                xpc_dictionary_set_int64(error, "code", Int64(code))
                xpc_dictionary_set_value(reply, "CoreDevice.error", error)
            }
            #expect(try await settings.getIfSupported(declaration, runtimeVersion: version << 16) == nil)
        }
        for (domain, code) in [("com.apple.dt.CoreDeviceError", 1), ("NSCocoaErrorDomain", 4097), ("fixture-provider", 21035)] {
            peers.reply = { _, reply in
                let error = xpc_dictionary_create(nil, nil, 0)
                xpc_dictionary_set_string(error, "domain", domain)
                xpc_dictionary_set_int64(error, "code", Int64(code))
                xpc_dictionary_set_value(reply, "CoreDevice.error", error)
            }
            await #expect { try await settings.getIfSupported("GetLiquidGlassConfigurationActionDeclaration", runtimeVersion: 26 << 16) } throws: {
                let error = $0 as NSError
                return error.domain == domain && error.code == code
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingASimulatorSettingReadClosesThePendingGuestRequest() async throws {
        let peers = GuestHIDPeerFixture()
        peers.holdsReplies = true
        let guest = SimulatorGuestHID(codec: try await GuestHIDCodec(runtime: .shared), connect: peers.connect)
        let settings = GuestSettingsActions(guest: guest, identifier: "simulator-not-in-coredevice")
        let reading = Task { try await settings.get("GetReduceMotionActionDeclaration") }
        _ = await peers.messages(to: "com.apple.coredevice.feature.customizeappearancesettings", count: 1)
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
    }

    @Test func nativeTrackpadGesturesBeginWhereTheScreenNowShowsTheStillPointer() async throws {
        let runtime = ABIRuntime.shared
        let transport = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: runtime))
        let trackpad = NativeDeviceTrackpad(gestures: NativeTrackpadGestures { transport })
        var failures: [String] = []
        trackpad.onFailure = { failures.append($0.localizedDescription) }
        let placement = try GuestPointerReports(runtime: runtime).placement

        // A mouse movement places the trackpad's hidden pointer. The canvas then moves the screen under the still Mac
        // pointer, so a scroll, a pinch, and each of a mouse wheel's events first move the hidden pointer to what the
        // screen now shows under the Mac pointer. A gesture's later steps, including its momentum, stay where it began
        // even when the canvas moves meanwhile.
        trackpad.handle(try mouseMovement(sender: 0xA), coordinateTransform: CGAffineTransform(scaleX: 1 / 2000, y: 1 / 2000))
        let scroll = try trackpadScroll(.began, delta: -10, sender: 0xA)
        let pinch = try trackpadPinch(.began, sender: 0xA)
        let wheel = try trackpadScroll(nil, units: .line, delta: -3, sender: 0xA)
        let panned = showing(CGPoint(x: 0.3, y: 0.8), at: scroll), zoomed = showing(CGPoint(x: 0.6, y: 0.2), at: pinch)
        for (event, transform) in try [(scroll, panned), (trackpadScroll(.changed, delta: -30, sender: 0xA), zoomed),
                                       (trackpadScroll(nil, momentum: .begin, delta: -20, sender: 0xA), zoomed), (pinch, zoomed),
                                       (trackpadPinch(.changed, magnification: 0.2, sender: 0xA), panned),
                                       (wheel, showing(CGPoint(x: 0.5, y: 0.4), at: wheel))] {
            trackpad.handle(event, coordinateTransform: transform)
        }
        try await trackpad.stop()
        let placements = try #require(transport.services.first { $0.sender == 0 }).sent.map(placement)
        #expect(placements == [CGPoint(x: 0.3, y: 0.8), CGPoint(x: 0.6, y: 0.2), CGPoint(x: 0.5, y: 0.4)])
        let gestures = try #require(transport.services.first { $0.sender == 0xA }).sent.dropFirst().map(placement)
        #expect(gestures == Array(repeating: nil, count: 6) && failures.isEmpty)
    }

    @Test func remotePinchesBeginWhereTheScreenNowShowsTheStillPointer() async throws {
        let trackpads = TrackpadFixtureTransport(bindings: try await NativeTrackpadBindings(runtime: .shared))
        let transport = ScreenFixtureTransport()
        transport.gestures = NativeTrackpadGestures { trackpads }
        let session = RemoteDeviceScreenSession(device: try device()) { _, _, _ in transport }
        try await session.start()
        let placement = try GuestPointerReports(runtime: .shared).placement

        // Without a pointer connection, as on a resized app's dedicated display, a mouse movement places the trackpad's
        // hidden pointer. The canvas then moves the screen under the still Mac pointer, so a pinch first moves the hidden
        // pointer to what the screen shows there as the pinch begins. Its later steps stay where it began.
        transport.inputCapabilities = [.digitizer, .gesture]
        let movement = try mouseMovement(sender: 0xA)
        transport.pointerTransform = CGAffineTransform(scaleX: 1 / 2000, y: 1 / 2000)
        try await session.sendPointerEvent(
            with: movement, at: #require(session.inputLocations(atWindowPoint: movement.locationInWindow)))
        let pinch = try trackpadPinch(.began, sender: 0xA)
        transport.pointerTransform = showing(CGPoint(x: 0.6, y: 0.2), at: pinch)
        try await session.sendTrackpadGesture(pinch)
        transport.pointerTransform = showing(CGPoint(x: 0.3, y: 0.8), at: pinch)
        for event in try [trackpadPinch(.changed, magnification: 0.2, sender: 0xA), trackpadPinch(.ended, sender: 0xA)] {
            try await session.sendTrackpadGesture(event)
        }
        // A pointer capability does not change where the report route places a gesture.
        transport.inputCapabilities.insert(.pointer)
        try await session.sendTrackpadGesture(trackpadPinch(.began, sender: 0xA))
        try await session.stop()
        let placements = try #require(trackpads.services.first { $0.sender == 0 }).sent.map(placement)
        #expect(placements == [CGPoint(x: 0.6, y: 0.2), CGPoint(x: 0.3, y: 0.8)])
        let gestures = try #require(trackpads.services.first { $0.sender == 0xA }).sent.dropFirst().map(placement)
        #expect(gestures == Array(repeating: nil, count: 4))
    }

    @Test func disconnectedHIDServicesRetireWithoutCallingTheirEndedRemoteProcess() async throws {
        var nativeCalls = 0
        let service = CoreDeviceHIDService(
            send: { _ in },
            reset: {
                nativeCalls += 1; throw ScreenFixtureError.stream
            },
            remove: {
                nativeCalls += 1; throw ScreenFixtureError.cleanup
            }, isConnected: { false })
        try await service.stop()
        try await service.stop()
        #expect(service.isRemoved && nativeCalls == 0)
    }

    @Test func failedHIDServiceRemovalKeepsTheOwnedServiceForCleanupRetry() async throws {
        var removes = 0
        var resets = 0
        let service = CoreDeviceHIDService(send: { _ in }, reset: {
            resets += 1
            throw ScreenFixtureError.stream
        }, remove: {
            removes += 1
            if removes == 1 { throw ScreenFixtureError.cleanup }
        })
        do { try await service.stop(); Issue.record("Cleanup failure was lost") }
        catch { #expect(error.localizedDescription.contains("fixture stream failed") && error.localizedDescription.contains("fixture cleanup failed")) }
        #expect(!service.isRemoved)
        await #expect(throws: ScreenFixtureError.stream) { try await service.stop() }
        #expect(service.isRemoved && removes == 2 && resets == 2)
        let report = try await CoreDeviceDigitizerReports(runtime: .shared).make(point: .zero, second: nil, phase: .began, edge: .none)
        #expect(throws: DeviceIOError.self) { try service.send(report) }
        try await service.stop()
        #expect(removes == 2 && resets == 2)
    }

    @Test func keyboardServicesCarryTheMacKeyboardLayoutAndReportsInCoreDevicesModule() async throws {
        let runtime = ABIRuntime.shared
        let bindings = try await NativeKeyboardBindings(runtime: runtime)
        for (standardType, countryCode) in [(2, 15), (0, 33)] {
            let descriptor = try bindings.descriptor(serviceID: 0x1234, properties: [
                "PrimaryUsagePage": 1, "PrimaryUsage": 6, "DeviceUsagePairs": [["DeviceUsagePage": 1, "DeviceUsage": 6]],
                "StandardType": standardType, "CountryCode": countryCode, "Product": "Fixture Keyboard",
            ])
            let identity = try bindings.identity(of: descriptor)
            #expect(identity.standardType == UInt8(standardType) && identity.countryCode == UInt8(countryCode))
            #expect(identity.isHardwareKeyboard && identity.product == "Fixture Keyboard")
        }
        let main = try bindings.identity(of: bindings.mainKeyboardDescriptor())
        #expect(main.isHardwareKeyboard && main.standardType == nil, "\(main)")
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let data = try runtime.resolveAndWait(.swift(.type("Foundation.Data")))
        let readData = try report.type.resolveAndWait(.swift(.getter("data", as: (() -> Data).self,
            valueABIs: [report.type: report.abi, data: try .structure(named: data.name, fields: [.uint64, .uint64])],
            receiverABI: report.abi)))
        let translator = try bindings.makeTranslator()
        // Eisu exists only on JIS keyboards; its press and release must both reach CoreDevice's keyboard service.
        let reports = try [NSEvent.EventType.keyDown, .keyUp].map { type in
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(kVK_JIS_Eisu)))
            #expect(try bindings.lookup.sender(of: event) == 0)
            let values = try translator.reports(for: event)
            #expect(values.count == 1 && values.allSatisfy { $0.value.type == report.type })
            return try values.map { try unsafe readData.unsafeInvoke(on: $0.value) }
        }
        #expect(reports[0] != reports[1])
    }

    @Test(.enabled(if: !macKeyboardLayouts.isEmpty, "Requires a Mac keyboard whose HID service publishes StandardType"))
    func keyboardServicesCarryTheLayoutEachMacKeyboardPublishes() async throws {
        let bindings = try await NativeKeyboardBindings(runtime: .shared)
        for layout in macKeyboardLayouts {
            let properties = try #require(try bindings.lookup.properties(ofHIDService: layout.serviceID))
            let identity = try bindings.identity(of: bindings.descriptor(serviceID: layout.serviceID, properties: properties))
            #expect(identity.standardType == layout.standardType, "Registry entry 0x\(String(layout.serviceID, radix: 16)): \(identity)")
        }
    }

    @Test func nativeKeyboardKeepsEachMacKeyboardsServiceAndSendsSynthesizedReleasesToEachOne() async throws {
        _ = NSApplication.shared
        let transport = KeyboardFixtureTransport()
        let keyboard = NativeDeviceKeyboard(transport: transport)
        var failures: [String] = []
        keyboard.onFailure = { failures.append($0.localizedDescription) }
        let display = NSObject()
        var events: [NSEvent] = []
        func key(_ type: NSEvent.EventType, sender: UInt64 = 0, repeating: Bool = false) throws -> NSEvent {
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: type == .flagsChanged ? "" : "a", charactersIgnoringModifiers: type == .flagsChanged ? "" : "a",
                isARepeat: repeating, keyCode: 0))
            // Retaining each event keeps its identity unique.
            events.append(event)
            transport.senders[ObjectIdentifier(event)] = sender
            return event
        }
        keyboard.setEnabled(true, for: display)
        // Before any Mac keyboard sends input, synthesized input, such as automation's, uses the main keyboard.
        let typed = try key(.keyDown)
        keyboard.handle(typed)
        // The main keyboard's removal fails once while the next removal waits for it, which retries it.
        try #require(transport.keyboards.first).stopFailures = 1
        let unknown = try key(.keyUp, sender: 0x99)
        keyboard.handle(unknown)
        // The first Mac keyboard input removes the main keyboard and then receives synthesized input.
        let builtIn = try key(.keyDown, sender: 0xA)
        keyboard.handle(builtIn)
        keyboard.handle(try key(.keyDown, sender: 0xA, repeating: true))
        let syntheticUp = try key(.keyUp)
        keyboard.handle(syntheticUp)
        let external = try key(.keyDown, sender: 0xB)
        keyboard.handle(external)
        // A synthesized release also reaches the keyboards that are no longer active.
        let release = try key(.flagsChanged)
        NSApp.sendEvent(release)
        keyboard.setEnabled(false, for: display)
        NSApp.sendEvent(try key(.flagsChanged))
        try await keyboard.removeServices()
        #expect(transport.keyboards.map(\.sender) == [nil, 0xA, 0xB])
        // Losing the last display releases the key 0xB still holds.
        let keyRelease = try #require(transport.keyboards.last?.events.last)
        #expect(keyRelease.type == .keyUp && keyRelease.keyCode == external.keyCode)
        #expect(transport.keyboards.map { $0.events.map(ObjectIdentifier.init) }
            == [[typed, unknown], [builtIn, syntheticUp, release], [external, release, keyRelease]].map { $0.map(ObjectIdentifier.init) })
        #expect(transport.keyboards.map(\.stops) == [2, 1, 1])

        // After reconnection, synthesized input recreates the active Mac keyboard with released state.
        // Its failures are reported, and a service that could not be removed is removed by the next attempt.
        keyboard.handle(try key(.keyDown))
        let recreated = try #require(transport.keyboards.last)
        recreated.sendFailures = 1
        recreated.stopFailures = 1
        let released = try key(.keyUp, sender: 0xB)
        keyboard.handle(released)
        await #expect(throws: RemoteScreenError.self) { try await keyboard.removeServices() }
        try await keyboard.stop()
        #expect(transport.keyboards.map(\.sender) == [nil, 0xA, 0xB, 0xB])
        #expect(recreated.events.map(ObjectIdentifier.init) == [ObjectIdentifier(released)] && recreated.stops == 2)
        #expect(failures == ["fixture cleanup failed", "fixture stream failed"])
        keyboard.handle(try key(.keyDown, sender: 0xA))
        try await keyboard.removeServices()
        #expect(transport.keyboards.count == 4)
    }

    @Test func nativeKeyboardModifiersStayWithTheKeyboardsThatHoldThem() async throws {
        let runtime = ABIRuntime.shared
        let bindings = try await NativeKeyboardBindings(runtime: runtime)
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let data = try runtime.resolveAndWait(.swift(.type("Foundation.Data")))
        let readData = try report.type.resolveAndWait(.swift(.getter("data", as: (() -> Data).self,
            valueABIs: [report.type: report.abi, data: try .structure(named: data.name, fields: [.uint64, .uint64])],
            receiverABI: report.abi)))
        let translation = {
            let translator = try bindings.makeTranslator()
            return { (event: NSEvent) throws -> [Data] in try translator.reports(for: event).map { try unsafe readData.unsafeInvoke(on: $0.value) } }
        }
        let transport = KeyboardFixtureTransport()
        transport.makeTranslation = translation
        let keyboard = NativeDeviceKeyboard(transport: transport)
        var failures: [String] = []
        keyboard.onFailure = { failures.append($0.localizedDescription) }
        var events: [NSEvent] = []
        func key(_ type: NSEvent.EventType, _ code: Int, sender: UInt64 = 0, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: type == .flagsChanged ? "" : "a", charactersIgnoringModifiers: type == .flagsChanged ? "" : "a",
                isARepeat: false, keyCode: UInt16(code)))
            // Retaining each event keeps its identity unique.
            events.append(event)
            transport.senders[ObjectIdentifier(event)] = sender
            return event
        }
        // Focus synchronizes a Shift held before any Mac keyboard typed, which the main keyboard takes.
        let focus = try key(.flagsChanged, 0, flags: .shift)
        // The first Mac keyboard's key carries Shift, a modifier change its observer has not seen.
        let shifted = [try key(.keyDown, kVK_ANSI_A, sender: 0xA, flags: .shift), try key(.keyUp, kVK_ANSI_A, sender: 0xA, flags: .shift)]
        // Another keyboard types while the first one holds Shift, and then focus is lost.
        let other = [try key(.keyDown, kVK_ANSI_B, sender: 0xB, flags: .shift), try key(.keyUp, kVK_ANSI_B, sender: 0xB, flags: .shift)]
        let lostFocus = try key(.flagsChanged, 0)
        for event in [focus] + shifted + other + [lostFocus] { keyboard.handle(event) }
        try await keyboard.removeServices()

        // The keyboard holding Shift types a shifted key and releases Shift; the other one leaves Shift to it.
        func reports(_ events: [NSEvent]) throws -> [Data] {
            let translate = try translation()
            return try events.flatMap { try translate($0) }
        }
        let expected = [try reports([focus]), try reports([focus] + shifted + [lostFocus]), try reports(other)]
        #expect(transport.keyboards.map(\.sender) == [nil, 0xA, 0xB])
        #expect(transport.keyboards.map(\.reports) == expected)

        // A modifier change carries the modifiers of every Mac keyboard. A modifier one keyboard releases is released on
        // the others too: B types Command-A after A releases Shift, and nothing stays held after B releases Command.
        let commandA = [try key(.keyDown, kVK_ANSI_A, sender: 0xB, flags: .command), try key(.keyUp, kVK_ANSI_A, sender: 0xB, flags: .command)]
        let changes = [try key(.flagsChanged, kVK_Shift, sender: 0xA, flags: .shift),
                       try key(.flagsChanged, kVK_Command, sender: 0xB, flags: [.shift, .command]),
                       try key(.flagsChanged, kVK_Shift, sender: 0xA, flags: .command)]
            + commandA + [try key(.flagsChanged, kVK_Command, sender: 0xB)]
        for event in changes { keyboard.handle(event) }
        try await keyboard.removeServices()
        func holding(_ flags: NSEvent.ModifierFlags) throws -> NSEvent { try key(.flagsChanged, 0, flags: flags) }
        let released = [
            try reports([holding(.shift), holding(.command), holding([])]),
            try reports([holding([.shift, .command]), holding(.command)] + commandA + [holding([])]),
        ]
        #expect(transport.keyboards.dropFirst(3).map(\.reports) == released)
        #expect(failures.isEmpty)
    }

    @Test func nativeKeyboardPressesTheJISInputModeKeysWhoseKeyDownsTheMacTook() async throws {
        let runtime = ABIRuntime.shared
        let bindings = try await NativeKeyboardBindings(runtime: runtime)
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let data = try runtime.resolveAndWait(.swift(.type("Foundation.Data")))
        let readData = try report.type.resolveAndWait(.swift(.getter("data", as: (() -> Data).self,
            valueABIs: [report.type: report.abi, data: try .structure(named: data.name, fields: [.uint64, .uint64])],
            receiverABI: report.abi)))
        let translation = {
            let translator = try bindings.makeTranslator()
            return { (event: NSEvent) throws -> [Data] in try translator.reports(for: event).map { try unsafe readData.unsafeInvoke(on: $0.value) } }
        }
        let transport = KeyboardFixtureTransport()
        transport.makeTranslation = translation
        let keyboard = NativeDeviceKeyboard(transport: transport)
        var events: [NSEvent] = []
        func key(_ type: NSEvent.EventType, _ code: Int) throws -> NSEvent {
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)))
            events.append(event)
            transport.senders[ObjectIdentifier(event)] = 0xA
            return event
        }
        // The Mac's input method took the 英数 key's key-down; the かな key arrives whole, as without an input method.
        let eisu = try key(.keyUp, kVK_JIS_Eisu)
        let kana = [try key(.keyDown, kVK_JIS_Kana), try key(.keyUp, kVK_JIS_Kana)]
        for event in [eisu] + kana { keyboard.handle(event) }
        try await keyboard.removeServices()

        let translate = try translation()
        let press = try translate(try key(.keyDown, kVK_JIS_Eisu))
        #expect(!press.isEmpty)
        #expect(transport.keyboards.map(\.reports) == [press + (try translate(eisu)) + (try kana.flatMap { try translate($0) })])
    }

    @Test func nativeKeyboardReleasesHeldKeysWhenTheLastDisplayLosesTheKeyboard() async throws {
        let runtime = ABIRuntime.shared
        let bindings = try await NativeKeyboardBindings(runtime: runtime)
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let data = try runtime.resolveAndWait(.swift(.type("Foundation.Data")))
        let readData = try report.type.resolveAndWait(.swift(.getter("data", as: (() -> Data).self,
            valueABIs: [report.type: report.abi, data: try .structure(named: data.name, fields: [.uint64, .uint64])],
            receiverABI: report.abi)))
        let translation = {
            let translator = try bindings.makeTranslator()
            return { (event: NSEvent) throws -> [Data] in try translator.reports(for: event).map { try unsafe readData.unsafeInvoke(on: $0.value) } }
        }
        let transport = KeyboardFixtureTransport()
        transport.makeTranslation = translation
        let keyboard = NativeDeviceKeyboard(transport: transport)
        var failures: [String] = []
        keyboard.onFailure = { failures.append($0.localizedDescription) }
        var events: [NSEvent] = []
        func key(_ type: NSEvent.EventType, _ code: Int, sender: UInt64 = 0, timestamp: TimeInterval = 0) throws -> NSEvent {
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: timestamp, windowNumber: 0,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: UInt16(code)))
            // Retaining each event keeps its identity unique.
            events.append(event)
            transport.senders[ObjectIdentifier(event)] = sender
            return event
        }
        let display = NSObject()
        let otherDisplay = NSObject()
        keyboard.setEnabled(true, for: display)
        keyboard.setEnabled(true, for: otherDisplay)
        let held = [try key(.keyDown, kVK_ANSI_A, sender: 0xA), try key(.keyDown, kVK_ANSI_B, sender: 0xB)]
        for event in held { keyboard.handle(event) }
        // While another display has the keyboard, key-ups still arrive there, so the keys stay held.
        keyboard.setEnabled(false, for: otherDisplay)
        let typed = [try key(.keyDown, kVK_ANSI_C, sender: 0xA), try key(.keyUp, kVK_ANSI_C, sender: 0xA)]
        for event in typed { keyboard.handle(event) }
        // The held keys' key-ups reach another window once the last display loses the keyboard.
        keyboard.setEnabled(false, for: display)
        keyboard.setEnabled(true, for: display)
        let next = try key(.keyDown, kVK_ANSI_D, sender: 0xA)
        keyboard.handle(next)
        try await keyboard.removeServices()

        func reports(_ events: [NSEvent]) throws -> [Data] {
            let translate = try translation()
            return try events.flatMap { try translate($0) }
        }
        try #require(transport.keyboards.map(\.sender) == [0xA, 0xB])
        // A report carries its event's time, and each synthesized key-up has the time of the release.
        let releaseTimes = try transport.keyboards.map { service in
            try #require(service.events.first { received in !events.contains { $0 === received } }).timestamp
        }
        // Each keyboard releases its keys and keeps its guest service; the next key is pressed alone.
        let expected = [
            try reports([held[0]] + typed + [key(.keyUp, kVK_ANSI_A, timestamp: releaseTimes[0]), next]),
            try reports([held[1], key(.keyUp, kVK_ANSI_B, timestamp: releaseTimes[1])]),
        ]
        #expect(transport.keyboards.map(\.reports) == expected)
        #expect(transport.keyboards.map(\.stops) == [1, 1])
        #expect(failures.isEmpty)
    }

    private func wait(_ session: RemoteDeviceScreenSession, until condition: @escaping @MainActor () -> Bool) async {
        if condition() { return }
        await withCheckedContinuation { continuation in
            session.onStateChange = {
                if condition() { session.onStateChange = nil; continuation.resume() }
            }
        }
    }

    private func device(identifier: String = "command-identifier") throws -> CoreDeviceInventoryRecord {
        return CoreDeviceInventoryRecord(identifier: identifier, udid: "hardware-identifier", reality: "physical",
            reportedName: "Fixture Device", connectionState: "connected")
    }
}

/// Stands in for the blocking AVCaptureSession calls: each really blocks the stream's session queue until released.
private final class HeldCaptureSession: Sendable {
    private struct State {
        var entered: [String] = []
        var left: Set<String> = []
        var released: Set<String> = []
        var gates: [String: DispatchSemaphore] = [:]
        var watchers: [(String, Bool, CheckedContinuation<Void, Never>)] = []
    }
    private let state = Mutex(State())
    private let openFailure: (any Error)?

    init(openFailure: (any Error)? = nil) { self.openFailure = openFailure }

    var entered: [String] { state.withLock { $0.entered } }

    var lifecycle: RemoteScreenCaptureStream.Lifecycle {
        RemoteScreenCaptureStream.Lifecycle(open: { [self] _, _, _ in
            block("open")
            if let openFailure { throw openFailure }
        }, close: { [self] in block("close") })
    }

    func block(_ call: String) {
        let gate = DispatchSemaphore(value: 0)
        let (held, ready) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
            state.entered.append(call)
            state.gates[call] = gate
            let ready = state.watchers.filter { $0.0 == call && !$0.1 }.map(\.2)
            state.watchers.removeAll { $0.0 == call && !$0.1 }
            return (!state.released.contains(call), ready)
        }
        for watcher in ready { watcher.resume() }
        if held { gate.wait() }
        let left = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.left.insert(call)
            let ready = state.watchers.filter { $0.0 == call && $0.1 }.map(\.2)
            state.watchers.removeAll { $0.0 == call && $0.1 }
            return ready
        }
        for watcher in left { watcher.resume() }
    }

    func release(_ calls: String...) {
        let gates = state.withLock { state in
            calls.compactMap { call -> DispatchSemaphore? in
                state.released.insert(call)
                return state.gates[call]
            }
        }
        for gate in gates { gate.signal() }
    }

    func untilEntered(_ call: String) async { await until(call, left: false) }
    func untilLeft(_ call: String) async { await until(call, left: true) }

    private func until(_ call: String, left: Bool) async {
        await withCheckedContinuation { (watcher: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state -> Bool in
                if left ? state.left.contains(call) : state.entered.contains(call) { return true }
                state.watchers.append((call, left, watcher))
                return false
            }
            if ready { watcher.resume() }
        }
    }
}

/// Builds a BGRA frame like the capture output's, optionally without IOSurface backing.
private func capturedFrame(
    width: Int, height: Int, bgra: [UInt8], ioSurface: Bool = true,
    bgraAt: ((Int, Int) -> [UInt8])? = nil
) throws -> sending CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes: [String: Any] = ioSurface ? [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] : [:]
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
    let frame = try #require(buffer, "CoreVideo status \(status)")
    #expect((CVPixelBufferGetIOSurface(frame) != nil) == ioSurface)
    #expect(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(frame, []) }
    let base = try #require(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(frame)
    for row in 0..<height {
        for column in 0..<width {
            for (channel, value) in (bgraAt?(column, row) ?? bgra).enumerated() {
                base[row * bytesPerRow + column * 4 + channel] = value
            }
        }
    }
    return frame
}

/// The layouts the Mac's keyboard HID services publish in their registry entries, independently of the HID event
/// system, which withholds them from some clients. CountryCode is left out: the HID event system, which Device Hub
/// also reads, can report 0 (not localized) where the registry has a country, and the guest takes the layout from StandardType.
private let macKeyboardLayouts: [(serviceID: UInt64, standardType: UInt8)] = {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDEventService"), &iterator) == KERN_SUCCESS
    else { return [] }
    defer { IOObjectRelease(iterator) }
    var layouts: [(serviceID: UInt64, standardType: UInt8)] = []
    while case let entry = IOIteratorNext(iterator), entry != IO_OBJECT_NULL {
        defer { IOObjectRelease(entry) }
        func property(_ key: String) -> Int? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
        }
        var serviceID: UInt64 = 0
        guard property(kIOHIDPrimaryUsagePageKey) == kHIDPage_GenericDesktop, property(kIOHIDPrimaryUsageKey) == kHIDUsage_GD_Keyboard,
              let standardType = property(kIOHIDStandardTypeKey).flatMap(UInt8.init(exactly:)),
              IORegistryEntryGetRegistryEntryID(entry, &serviceID) == KERN_SUCCESS else { continue }
        layouts.append((serviceID, standardType))
    }
    return layouts
}()

@MainActor
private final class PostureFixtureTransport: DevicePostureTransport {
    private let stream: AsyncThrowingStream<Double?, any Error>
    let updates: AsyncThrowingStream<Double?, any Error>.Continuation
    private var began: CheckedContinuation<Void, Never>?
    private(set) var didBegin = false
    private var sentEvent: CheckedContinuation<Void, Never>?
    private var didSend = false
    private var didFinish: CheckedContinuation<Void, Never>?
    private var processed: CheckedContinuation<Void, Never>?
    private var pendingSend: CheckedContinuation<Void, Never>?
    var holdsSend = false
    var sendError: (any Error)?
    private(set) var sent: [DevicePosture] = []
    private(set) var finished = false

    init() { (stream, updates) = AsyncThrowingStream.makeStream() }

    func observe(_ update: @escaping @MainActor (Double?) -> Void) async throws {
        didBegin = true
        began?.resume(); began = nil
        defer { finished = true; didFinish?.resume(); didFinish = nil }
        for try await angle in stream {
            update(angle)
            processed?.resume(); processed = nil
        }
    }

    func send(_ posture: DevicePosture) async throws {
        didSend = true
        sentEvent?.resume(); sentEvent = nil
        if holdsSend { await withCheckedContinuation { pendingSend = $0 } }
        try Task.checkCancellation()
        if let sendError { throw sendError }
        sent.append(posture)
    }

    func emit(_ angle: Double?) async { await withCheckedContinuation { processed = $0; updates.yield(angle) } }
    func waitForObservation() async { if !didBegin { await withCheckedContinuation { began = $0 } } }
    func waitForSend() async { if !didSend { await withCheckedContinuation { sentEvent = $0 } } }
    func waitForFinish() async { if !finished { await withCheckedContinuation { didFinish = $0 } } }
    func finishSend() { pendingSend?.resume(); pendingSend = nil }
}

private enum ScreenFixtureError: LocalizedError {
    case stream, cleanup
    var errorDescription: String? { self == .stream ? "fixture stream failed" : "fixture cleanup failed" }
}

@MainActor
private final class KeyboardFixtureTransport: NativeKeyboardTransport {
    final class Keyboard: NativeKeyboardService {
        /// Nil for the main keyboard.
        let sender: UInt64?
        /// The real translation into report bytes, when the fixture has one.
        let translate: ((NSEvent) throws -> [Data])?
        /// Retained, so that the synthesized events the test does not retain also keep unique identities.
        var events: [NSEvent] = []
        var reports: [Data] = []
        private(set) var modifierFlags: NSEvent.ModifierFlags = []
        private(set) var heldKeyCodes: Set<UInt16> = []
        var stops = 0
        var sendFailures = 0
        var stopFailures = 0
        init(sender: UInt64?, translate: ((NSEvent) throws -> [Data])?) {
            self.sender = sender
            self.translate = translate
        }
        func send(_ event: NSEvent) async throws {
            if sendFailures > 0 { sendFailures -= 1; throw ScreenFixtureError.stream }
            events.append(event)
            if let translate { reports += try translate(event) }
            switch event.type {
            case .flagsChanged: modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            case .keyDown: heldKeyCodes.insert(event.keyCode)
            case .keyUp: heldKeyCodes.remove(event.keyCode)
            default: break
            }
        }
        func stop() async throws {
            stops += 1
            if stopFailures > 0 { stopFailures -= 1; throw ScreenFixtureError.cleanup }
        }
    }

    /// Synthesized events have no sender, as AppKit creates them.
    var senders: [ObjectIdentifier: UInt64] = [:]
    let macSenders: Set<UInt64> = [0xA, 0xB]
    /// Gives each keyboard its own translation, as each real keyboard has its own observer.
    var makeTranslation: (() throws -> (NSEvent) throws -> [Data])?
    var keyboards: [Keyboard] = []

    func sender(of event: NSEvent) throws -> UInt64 { senders[ObjectIdentifier(event)] ?? 0 }

    func makeKeyboard(forSender sender: UInt64) throws -> (any NativeKeyboardService)? {
        guard macSenders.contains(sender) else { return nil }
        let keyboard = Keyboard(sender: sender, translate: try makeTranslation?())
        keyboards.append(keyboard)
        return keyboard
    }

    func makeMainKeyboard() throws -> any NativeKeyboardService {
        let keyboard = Keyboard(sender: nil, translate: try makeTranslation?())
        keyboards.append(keyboard)
        return keyboard
    }
}

/// Stands in for the device's service creation; the senders and gesture translation are UniversalHIDKit's own.
@MainActor
private final class TrackpadFixtureTransport: NativeTrackpadTransport {
    final class Service {
        let sender: UInt64
        /// The reports the device received, in order.
        var sent: [NativeSwiftValue] = []
        var reports: Int { sent.count }
        var sendFailures = 0
        var resets = 0
        var removes = 0
        var removeFailures = 0
        init(sender: UInt64) { self.sender = sender }
    }

    private let bindings: NativeTrackpadBindings
    /// The registry IDs of the Mac's HID services.
    let macSenders: Set<UInt64> = [0xA, 0xB]
    /// Holds a service's creation, whose reply the device sends after other input can arrive.
    var connecting: ScreenFixtureGate?
    private(set) var lookups: [UInt64] = []
    private(set) var services: [Service] = []

    init(bindings: NativeTrackpadBindings) { self.bindings = bindings }

    func sender(of event: NSEvent) throws -> UInt64 { try bindings.lookup.sender(of: event) }

    func connect(sender: UInt64) async throws -> NativeTrackpadGestures.Service? {
        lookups.append(sender)
        guard sender == 0 || macSenders.contains(sender) else { return nil }
        if sender != 0 { await connecting?.hold() }
        let record = Service(sender: sender)
        services.append(record)
        let service = CoreDeviceHIDService(send: { report in
            if record.sendFailures > 0 { record.sendFailures -= 1; throw ScreenFixtureError.stream }
            record.sent.append(report)
        }, reset: { record.resets += 1 }, remove: {
            record.removes += 1
            if record.removeFailures > 0 { record.removeFailures -= 1; throw ScreenFixtureError.cleanup }
        })
        return (service, try bindings.makeTranslator())
    }
}

/// The registry IDs of the trackpad services that the HID event system lists, where a trackpad's multitouch device
/// rather than its registry event driver is the touch pad.
private let macTrackpads: [UInt64] = {
    let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] ?? []
    return services.filter { IOHIDServiceClientConformsTo($0, UInt32(kHIDPage_Digitizer), UInt32(kHIDUsage_Dig_TouchPad)) != 0 }
        .compactMap { (IOHIDServiceClientGetRegistryID($0) as? NSNumber)?.uint64Value }
}()

/// What a guest service descriptor tells the guest about the service and its pointer.
@MainActor
private struct GuestPointerService {
    let serviceID: UInt64
    let isPointer: Bool
    let hidesPointer: Bool?
    let routesPastShellPolicy: Bool?

    init(_ descriptor: NativeSwiftValue) throws {
        let runtime = ABIRuntime.shared
        let descriptorType = try runtime.resolveAndWait(.swift(.type("CoreDevice.HIDServiceDescriptor")))
        let serviceIDType = try runtime.resolveAndWait(.swift(.type("CoreDevice.HIDServiceID")))
        let abis: [NativeSwiftType: NativeType] = [descriptorType: try .opaque(named: descriptorType.name),
                                                   serviceIDType: try .opaque(named: serviceIDType.name)]
        func read<Value>(_ name: String, as _: Value.Type) throws -> Value {
            let getter = try descriptorType.resolveAndWait(.swift(.getter(name, as: (() -> Value).self,
                valueABIs: abis, receiverABI: abis[descriptorType])))
            return try unsafe getter.unsafeInvoke(on: descriptor)
        }
        let readID = try serviceIDType.resolveAndWait(.swift(.getter("id", as: (() -> UInt64).self,
            valueABIs: abis, receiverABI: abis[serviceIDType])))
        serviceID = try unsafe readID.unsafeInvoke(on: read("serviceID", as: NativeSwiftValue.self))
        isPointer = try read("isBackBoardPointer", as: Bool.self)
        hidesPointer = try read("suppressMousePointer", as: Bool?.self)
        routesPastShellPolicy = try read("routeEventsIgnoringSystemShellPolicy", as: Bool?.self)
    }
}

/// Reads where the reports that a guest trackpad service receives move its hidden pointer.
private struct GuestPointerReports {
    private let pointerID: UInt8
    private let rawID: NativeSwiftMethod<() -> UInt8>
    private let readID: NativeSwiftMethod<() -> NativeSwiftValue>
    private let makePointer: NativeSwiftFunction<(NativeSwiftValue) -> NativeSwiftValue>
    private let pointerX: NativeSwiftMethod<() -> Double>
    private let pointerY: NativeSwiftMethod<() -> Double>
    private let readButtonMask: NativeSwiftMethod<() -> UInt8>

    @MainActor init(runtime: ABIRuntime) throws {
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let pointer = try CoreDeviceHIDService.universalHIDType("AbsolutePointerReport", runtime: runtime)
        let reportID = try CoreDeviceHIDService.universalHIDType("ReportID", runtime: runtime)
        let abis: [NativeSwiftType: NativeType] = [
            report.type: report.abi,
            pointer: try .structure(named: pointer.name, fields: [.uint64, .uint64]),
            reportID: try .structure(named: reportID.name, fields: [.uint8]),
        ]
        rawID = try reportID.resolveAndWait(.swift(.getter("rawValue", as: (() -> UInt8).self, valueABIs: abis, receiverABI: abis[reportID])))
        readID = try report.type.resolveAndWait(.swift(.getter("reportID", as: (() -> NativeSwiftValue).self, valueABIs: abis, receiverABI: report.abi)))
        pointerID = try unsafe rawID.unsafeInvoke(on: pointer.resolveAndWait(.swift(.staticGetter("reportID",
            as: (() -> NativeSwiftValue).self, valueABIs: abis))).unsafeInvoke())
        makePointer = try pointer.resolveAndWait(.swift(.initializer("init(_report:)", as: ((NativeSwiftValue) -> NativeSwiftValue).self, valueABIs: abis)))
        pointerX = try pointer.resolveAndWait(.swift(.getter("x", as: (() -> Double).self, valueABIs: abis, receiverABI: abis[pointer])))
        pointerY = try pointer.resolveAndWait(.swift(.getter("y", as: (() -> Double).self, valueABIs: abis, receiverABI: abis[pointer])))
        readButtonMask = try pointer.resolveAndWait(
            .swift(.getter("buttonMask", as: (() -> UInt8).self, valueABIs: abis, receiverABI: abis[pointer])))
    }

    func buttonMask(_ report: NativeSwiftValue) throws -> UInt8 {
        try unsafe readButtonMask.unsafeInvoke(on: makePointer.unsafeInvoke(report.copy()))
    }

    /// Where `report` moves the service's hidden pointer, to the nearest thousandth, or nil for a gesture's report.
    func placement(_ report: NativeSwiftValue) throws -> CGPoint? {
        guard try unsafe rawID.unsafeInvoke(on: readID.unsafeInvoke(on: report)) == pointerID else { return nil }
        let position = try unsafe makePointer.unsafeInvoke(report.copy())
        return try unsafe CGPoint(x: (pointerX.unsafeInvoke(on: position) * 1000).rounded() / 1000,
                                  y: (pointerY.unsafeInvoke(on: position) * 1000).rounded() / 1000)
    }
}

/// Anonymous XPC listeners that stand in for the guest's HID services, one for each Mach service name that is looked up.
/// The production connections reach them as they reach the guest's own services.
@MainActor
private final class GuestHIDPeerFixture {
    /// The Mach service names looked up, in order.
    private(set) var lookUps: [String] = []
    /// Fills the reply to each message that expects one, before the service sends it.
    var reply: (@MainActor (xpc_object_t, xpc_object_t) throws -> Void)?
    var holdsReplies = false
    private var heldReplies: [xpc_object_t] = []
    private var connections: [xpc_connection_t] = []
    private var received: [String: [xpc_object_t]] = [:]
    private var waiters: [(name: String, count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    isolated deinit { connections.forEach(xpc_connection_cancel) }

    /// A connection, not yet activated, to a new listener for the service `name`.
    func connect(_ name: String) throws -> xpc_connection_t {
        lookUps.append(name)
        let listener = xpc_connection_create(nil, .main)
        xpc_connection_set_event_handler(listener) { [weak self] peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            nonisolated(unsafe) let connection = peer
            MainActor.assumeIsolated { self?.accept(connection, for: name) }
        }
        xpc_connection_activate(listener)
        connections.append(listener)
        return xpc_connection_create_from_endpoint(xpc_endpoint_create(listener))
    }

    /// The messages that the service `name` received, once it has received `count`.
    func messages(to name: String, count: Int) async -> [xpc_object_t] {
        if received[name, default: []].count < count {
            await withCheckedContinuation { waiters.append((name, count, $0)) }
        }
        return received[name, default: []]
    }

    /// Ends the connections that the services have, as a guest service that went away does.
    func endConnections() {
        connections.forEach(xpc_connection_cancel)
        connections.removeAll()
    }

    private func accept(_ peer: xpc_connection_t, for name: String) {
        connections.append(peer)
        xpc_connection_set_target_queue(peer, .main)
        xpc_connection_set_event_handler(peer) { [weak self] message in
            guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else { return }
            nonisolated(unsafe) let received = message
            MainActor.assumeIsolated { self?.receive(received, for: name) }
        }
        xpc_connection_activate(peer)
    }

    private func receive(_ message: xpc_object_t, for name: String) {
        received[name, default: []].append(message)
        if let response = xpc_dictionary_create_reply(message), let peer = xpc_dictionary_get_remote_connection(message) {
            if holdsReplies { heldReplies.append(response) }
            else {
                do { try reply?(message, response) } catch { Issue.record(error) }
                xpc_connection_send_message(peer, response)
            }
        }
        let count = received[name, default: []].count
        let ready = waiters.filter { $0.name == name && $0.count <= count }
        waiters.removeAll { $0.name == name && $0.count <= count }
        ready.forEach { $0.continuation.resume() }
    }
}

/// The UniversalHID requests that CoreDevice sends the guest, made from CoreDeviceUtilities' cases, and the replies that
/// the guest sends, written with Mercury's encoder in the form that CoreDevice decodes.
@MainActor
private struct UniversalHIDFixtureMessages {
    private let requestType: NativeSwiftType
    private let errorKey: String
    private let makeServiceID: NativeSwiftFunction<(UInt64) -> NativeSwiftValue>
    private let makeCreated: NativeSwiftFunction<(NativeSwiftValue) -> NativeSwiftValue>
    private let makeErrorContainer: NativeSwiftFunction<(NSError) -> NativeSwiftValue>
    private let encodeCreated: (NativeSwiftValue, xpc_object_t) throws -> Void
    private let encodeError: (NativeSwiftValue) throws -> xpc_object_t
    private let readData: NativeSwiftMethod<() -> Data>

    init(runtime: ABIRuntime) throws {
        requestType = try runtime.resolveAndWait(.swift(.type("CoreDeviceUtilities.DDIUniversalHIDServicePayload.Request")))
        let event = try runtime.resolveAndWait(.swift(.type("CoreDeviceUtilities.HIDXPCServiceEvent")))
        errorKey = try unsafe event.resolveAndWait(.swift(.staticGetter("errorFieldName", as: (() -> String).self))).unsafeInvoke()
        let serviceID = try runtime.resolveAndWait(.swift(.type("CoreDevice.HIDServiceID")))
        let created = try runtime.resolveAndWait(.swift(.type("CoreDeviceUtilities.DDIUniversalHIDServicePayload.CreatedServiceID")))
        let container = try runtime.resolveAndWait(.swift(.type("Mercury.NSErrorContainer")))
        let abis = try Dictionary(uniqueKeysWithValues: [serviceID, created, container].map { ($0, try NativeType.opaque(named: $0.name)) })
        makeServiceID = try serviceID.resolveAndWait(.swift(.initializer("init(id:)", as: ((UInt64) -> NativeSwiftValue).self,
            valueABIs: abis)))
        makeCreated = try created.resolveAndWait(.swift(.initializer("init(serviceID:)",
            as: ((NativeSwiftValue) -> NativeSwiftValue).self, valueABIs: abis)))
        makeErrorContainer = try container.resolveAndWait(.swift(.initializer("init(rawValue:)",
            as: ((NSError) -> NativeSwiftValue).self, valueABIs: abis)))
        let encoder = try runtime.resolveAndWait(.swift(.type("Mercury.XPCObjectEncoder")))
        let makeEncoder = try encoder.resolveAndWait(.swift(.initializer("init()", as: (() -> NativeSwiftValue).self)))
        let encodeInto = try encoder.resolveAndWait(.swift(.method(
            "Mercury.XPCObjectEncoder.encode<A where A: Swift.Encodable>(_: A, into: __C.OS_xpc_object) throws -> ()",
            as: ((NativeSwiftValue, xpc_object_t) throws -> Void).self, genericArguments: [.type(created)])))
        let encode = try encoder.resolveAndWait(.swift(.method(
            "Mercury.XPCObjectEncoder.encode<A where A: Swift.Encodable>(A) throws -> __C.OS_xpc_object",
            as: ((NativeSwiftValue) throws -> xpc_object_t).self, genericArguments: [.type(container)])))
        encodeCreated = { value, reply in try unsafe encodeInto.unsafeInvoke(on: makeEncoder.unsafeInvoke(), value, reply) }
        encodeError = { value in try unsafe encode.unsafeInvoke(on: makeEncoder.unsafeInvoke(), value) }
        let report = try CoreDeviceHIDService.reportABI(runtime: runtime)
        let data = try runtime.resolveAndWait(.swift(.type("Foundation.Data")))
        readData = try report.type.resolveAndWait(.swift(.getter("data", as: (() -> Data).self,
            valueABIs: [report.type: report.abi, data: try .structure(named: data.name, fields: [.uint64, .uint64])],
            receiverABI: report.abi)))
    }

    /// Fills `reply` with the ID of the service it created, which CoreDevice decodes from the reply itself.
    func create(_ reply: xpc_object_t, id: UInt64) throws {
        let value = try unsafe makeCreated.unsafeInvoke(makeServiceID.unsafeInvoke(id))
        try encodeCreated(value, reply)
    }

    /// Fills `reply` with the guest's `error`, which CoreDevice decodes from the reply's error field.
    func refuse(_ reply: xpc_object_t, with error: NSError) throws {
        let container = try unsafe makeErrorContainer.unsafeInvoke(error)
        let encoded = try encodeError(container)
        xpc_dictionary_set_value(reply, errorKey, encoded)
    }

    func createService(_ descriptor: NativeSwiftValue) async throws -> NativeSwiftValue {
        try await requestType.makeEnumCase(named: "createService", payload: descriptor)
    }

    /// The request that sends `report`, a report of CoreDevice's UniversalHID module, to the service `id`.
    func send(_ report: NativeSwiftValue, to id: UInt64) throws -> NativeSwiftValue {
        let data = try unsafe readData.unsafeInvoke(on: report)
        return try send(data, to: id)
    }

    func send(_ data: Data, to id: UInt64) throws -> NativeSwiftValue {
        let serviceID = try unsafe makeServiceID.unsafeInvoke(id)
        return try requestType.makeEnumCaseAndWait(named: "send", associatedValues: data, serviceID)
    }

    /// The request of the case `name` whose only associated value is the service `id`.
    func request(_ name: String, service id: UInt64) throws -> NativeSwiftValue {
        let serviceID = try unsafe makeServiceID.unsafeInvoke(id)
        return try requestType.makeEnumCaseAndWait(named: name, payload: serviceID)
    }
}

/// The Indigo events that CoreDevice's digitizer service sends, made with CoreDeviceUtilities' initializers
/// from the names of their native cases.
@MainActor
private struct IndigoFixtureEvents {
    private let eventType: NativeSwiftType
    private let edge: NativeSwiftType
    private let target: NativeSwiftType
    private let makePoint: NativeSwiftFunction<(CGFloat, CGFloat) -> NativeSwiftValue>
    private let makeTouch: NativeSwiftFunction<(NativeSwiftValue, NativeSwiftValue?, NativeSwiftValue, NativeSwiftValue, NativeSwiftValue) -> NativeSwiftValue>

    init(runtime: ABIRuntime) throws {
        let point = try runtime.resolveAndWait(.swift(.type("CoreDevice.DigitizerPoint")))
        let touch = try runtime.resolveAndWait(.swift(.type("CoreDeviceUtilities.IndigoDigitizerEvent")))
        eventType = try runtime.resolveAndWait(.swift(.type("CoreDevice.DigitizerEventType")))
        edge = try runtime.resolveAndWait(.swift(.type("CoreDevice.DigitizerEdge")))
        target = try runtime.resolveAndWait(.swift(.type("CoreDevice.DigitizerTarget")))
        let abis = try Dictionary(uniqueKeysWithValues: [point, touch, eventType, edge, target]
            .map { ($0, try NativeType.opaque(named: $0.name)) })
        makePoint = try point.resolveAndWait(.swift(.initializer("init(x:y:)", as: ((CGFloat, CGFloat) -> NativeSwiftValue).self,
            valueABIs: abis)))
        makeTouch = try touch.resolveAndWait(.swift(.initializer("init(pointOne:pointTwo:eventType:edge:target:)",
            as: ((NativeSwiftValue, NativeSwiftValue?, NativeSwiftValue, NativeSwiftValue, NativeSwiftValue) -> NativeSwiftValue).self, valueABIs: abis)))
    }

    /// A touch on the integrated screen.
    func touch(_ point: CGPoint, _ second: CGPoint?, _ type: String, edge side: String) throws -> NativeSwiftValue {
        try unsafe makeTouch.unsafeInvoke(makePoint.unsafeInvoke(point.x, point.y),
            second.map { try unsafe makePoint.unsafeInvoke($0.x, $0.y) }, eventType.makeEnumCase(named: type),
            edge.makeEnumCase(named: side), target.makeEnumCase(named: "mainScreen"))
    }
}

/// The pointer transform of a screen that the canvas turned, scaled, and moved so that it shows `target` at `event`'s
/// window location.
@MainActor
private func showing(_ target: CGPoint, at event: NSEvent) -> CGAffineTransform {
    let turn = CGAffineTransform(a: 0, b: 1 / 600, c: -1 / 300, d: 0, tx: 0, ty: 0)
    let turned = event.locationInWindow.applying(turn)
    return turn.concatenating(CGAffineTransform(translationX: target.x - turned.x, y: target.y - turned.y))
}

/// The gesture phases of a trackpad's magnify events.
private enum TrackpadPinchPhase: Int64 { case began = 1, changed = 2, ended = 4, cancelled = 8 }

/// AppKit makes a trackpad's magnify event from a zoom gesture, IOHIDEvent type 8, with its phase and magnification.
/// UniversalHIDKit reads the event's sender, the registry ID of the Mac HID service that sent it, from CGEvent field 87;
/// a synthesized event leaves it 0.
private func trackpadPinch(_ phase: TrackpadPinchPhase, magnification: Double = 0, sender: UInt64?, location: CGPoint? = nil) throws -> NSEvent {
    let event = try #require(CGEvent(source: nil))
    event.type = try #require(CGEventType(rawValue: 29))
    event.setIntegerValueField(try #require(CGEventField(rawValue: 110)), value: 8)
    event.setIntegerValueField(try #require(CGEventField(rawValue: 132)), value: phase.rawValue)
    event.setDoubleValueField(try #require(CGEventField(rawValue: 113)), value: magnification)
    if let sender { event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: Int64(sender)) }
    if let location { event.location = location }
    return try #require(NSEvent(cgEvent: event))
}

/// A trackpad's two-finger scroll step, or with no phases a mouse wheel's, whose sender UniversalHIDKit reads as it does a pinch's.
private func trackpadScroll(_ phase: CGScrollPhase?, momentum: CGMomentumScrollPhase = .none, units: CGScrollEventUnit = .pixel,
                            delta: Int32 = 0, sender: UInt64?, location: CGPoint? = nil) throws -> NSEvent {
    let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
    if let location { event.location = location }
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
    if let sender { event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: Int64(sender)) }
    return try #require(NSEvent(cgEvent: event))
}

/// A mouse movement, whose sender UniversalHIDKit reads as it does a pinch's.
private func mouseMovement(sender: UInt64?) throws -> NSEvent {
    let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 120, y: 200),
                                     mouseButton: .left))
    if let sender { event.setIntegerValueField(try #require(CGEventField(rawValue: 87)), value: Int64(sender)) }
    return try #require(NSEvent(cgEvent: event))
}

@MainActor
private final class ScreenFixtureTransport: RemoteScreenTransport {
    var inputCapabilities: Set<RemoteDeviceInputKind> = [.keyboard]
    let nativeInputView: NSView? = NSView()
    var drawsDevice = false
    var canCaptureScreenshot: Bool { !closed }
    var automaticFrames = false
    var failStart = false
    var onCapture: (() async -> Void)?
    var acquireResource: (() async -> ScreenFixtureResource)?
    var ownedResource: ScreenFixtureResource?
    let stopEvents = AsyncStream<Void>.makeStream()
    var recordingHandle: ScreenResizeRecordingHandle?
    var canRecordScreen: Bool { recordingHandle != nil }
    /// The screen's window-to-pointer transform; without one the screen has no input locations.
    var pointerTransform: CGAffineTransform?
    /// Receives the gesture input that CoreDeviceScreenInput sends to the trackpads' services.
    var gestures: NativeTrackpadGestures?
    /// Holds the next input inside `send(_:)` until the gate resumes.
    var holdingSend: ScreenFixtureGate?
    var sendFailures = 0
    /// The touches and buttons that reached the transport, and its releases, in order.
    private(set) var deliveries: [String] = []
    private(set) var recordedDisplay: String?
    func startRecording(displayUniqueID: String?) async throws -> any RemoteScreenRecordingHandle {
        recordedDisplay = displayUniqueID
        return try #require(recordingHandle)
    }
    func captureScreenshot() async throws -> CGImage {
        await onCapture?()
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }
    private let suspendStart: Bool
    var failCleanup: Bool
    private(set) var closed = false
    private(set) var releases = 0
    private(set) var pressed = RemoteScreenPressedInputs()
    var downKeys: Set<UInt16> { pressed.keys }
    private let capabilitySource: ScreenCapabilityFixtureSource?
    private var capabilityObservation: RemoteScreenInputCapabilityObservation?
    private var events: (@MainActor (RemoteScreenTransportEvent) -> Void)?
    private var pendingStart: CheckedContinuation<Void, any Error>?
    private var waitingForStart: CheckedContinuation<Void, Never>?
    private var didStart = false

    init(suspendStart: Bool = false, failCleanup: Bool = false, capabilitySource: ScreenCapabilityFixtureSource? = nil) {
        self.suspendStart = suspendStart
        self.failCleanup = failCleanup
        self.capabilitySource = capabilitySource
        if capabilitySource != nil { inputCapabilities = [] }
    }

    func start(events: @escaping @MainActor (RemoteScreenTransportEvent) -> Void) async throws {
        self.events = events
        if let source = capabilitySource {
            let observation = RemoteScreenInputCapabilityObservation(source: source, read: { try source.read() },
                invalidateInputs: { [weak self] in self?.pressed.discard(for: $0) })
            capabilityObservation = observation
            try observation.start(update: { [weak self] removed in
                guard let self else { return }
                self.inputCapabilities = self.capabilityObservation?.capabilities ?? []
                self.events?(removed.isEmpty ? .inputGeometryChanged : .inputCapabilitiesLost(removed))
            }, failure: { [weak self] in self?.events?(.failure($0)) })
        }
        didStart = true
        if suspendStart {
            try await withCheckedThrowingContinuation { continuation in
                pendingStart = continuation
                waitingForStart?.resume()
                waitingForStart = nil
            }
        }
        waitingForStart?.resume()
        waitingForStart = nil
        if let acquireResource {
            ownedResource = await acquireResource()
            try Task.checkCancellation()
        }
        if failStart { throw ScreenFixtureError.stream }
        events(.connected)
        if automaticFrames {
            events(.attributes(.init(aspectRatio: CGSize(width: 400, height: 600), contentsRect: CGRect(x: 0, y: 0, width: 1, height: 1), scaleFactor: 2, orientation: .portrait)))
            events(.frameReceived)
        }
    }

    func waitUntilStarting() async {
        if didStart { return }
        await withCheckedContinuation { waitingForStart = $0 }
    }

    func finishStarting() {
        let continuation = pendingStart
        pendingStart = nil
        continuation?.resume()
    }

    func send(_ input: RemoteScreenInput) async throws {
        if sendFailures > 0 { sendFailures -= 1; throw ScreenFixtureError.stream }
        if let holdingSend { self.holdingSend = nil; await holdingSend.hold() }
        pressed.record(input)
        switch input {
        case .trackpad(let event, let transform): try await gestures?.send(event, coordinateTransform: transform)
        case .pointerEvent(let event, let transform):
            try await gestures?.sendPointerEvent(event, coordinateTransform: transform)
        case .touch(_, _, let phase, _): deliveries.append("touch \(phase.rawValue)")
        case .contacts: deliveries.append("contacts")
        case .button(_, _, let state): deliveries.append("button \(state.rawValue)")
        default: break
        }
    }

    func inputLocations(atWindowPoint point: CGPoint, clampingToDisplay: Bool) -> RemoteDeviceInputLocations? {
        pointerTransform.map { RemoteDeviceInputLocations(touch: point.applying($0), pointer: point.applying($0), pointerTransform: $0) }
    }

    func releaseInputs() async throws {
        releases += 1
        deliveries.append("release")
        if failCleanup { throw ScreenFixtureError.cleanup }
        pressed = RemoteScreenPressedInputs()
    }

    func stop() async throws {
        defer { stopEvents.continuation.yield(()) }
        await capabilityObservation?.stop()
        let continuation = pendingStart
        pendingStart = nil
        continuation?.resume(throwing: CancellationError())
        try await releaseInputs()
        try ownedResource?.release()
        ownedResource = nil
        closed = true
    }

    func emit(_ event: RemoteScreenTransportEvent) { events?(event) }
}

extension ScreenFixtureTransport: NativeScreenInputTransport {}

private enum ScreenCapabilityFixture: Hashable {
    case hid(RemoteDeviceInputKind), unrelated
}

@MainActor
private final class ScreenCapabilityFixtureSource: RemoteScreenInputCapabilitySource {
    private let stream: AsyncThrowingStream<Set<RemoteDeviceInputKind>, any Error>
    let events: AsyncThrowingStream<Set<RemoteDeviceInputKind>, any Error>.Continuation
    private var values: Set<RemoteDeviceInputKind> = []
    private var changed: CheckedContinuation<Void, Never>?
    private var pendingChanges = 0
    private var onChange: (@MainActor (Set<RemoteDeviceInputKind>) -> Void)?
    var malformedSnapshot = false
    private(set) var reads = 0
    private(set) var finished = false

    init() { (stream, events) = AsyncThrowingStream.makeStream() }
    func read() throws -> Set<RemoteDeviceInputKind> {
        reads += 1
        return values
    }
    func follow(onSubscribed: @escaping @MainActor () throws -> Void,
                onChange: @escaping @MainActor (Set<RemoteDeviceInputKind>) -> Void) async throws {
        self.onChange = onChange
        defer { finished = true }
        try onSubscribed()
        for try await snapshot in stream {
            defer {
                if pendingChanges > 0 {
                    pendingChanges -= 1
                    if pendingChanges == 0 { changed?.resume(); changed = nil }
                }
            }
            let raw: Any = malformedSnapshot ? [0] : Set(snapshot.map(ScreenCapabilityFixture.hid)).union([.unrelated])
            let values = try CoreDeviceInputCapabilitySource.hashableCapabilities(in: raw)
            let kinds = Set(CoreDeviceScreenInput.features.keys.filter { values.contains(AnyHashable(ScreenCapabilityFixture.hid($0))) })
            onChange(kinds)
        }
    }
    func change(to value: Set<RemoteDeviceInputKind>) async { await buffer(snapshots: [value]) }
    func buffer(snapshots: [Set<RemoteDeviceInputKind>]) async {
        values = snapshots.last ?? values
        await withCheckedContinuation { continuation in
            changed = continuation
            pendingChanges = snapshots.count
            for snapshot in snapshots { events.yield(snapshot) }
        }
    }
    func lateChange() { onChange?([]) }
}

@MainActor
private final class ScreenResizeFixtureTransport: AppResizeTransport {
    let assertion = ScreenResizeFixtureSession()
    private var eligibilityStream: AsyncThrowingStream<AppResizeEligibility, any Error>?
    let eligibilityUpdates: AsyncThrowingStream<AppResizeEligibility, any Error>.Continuation
    var initialEligibility = AppResizeEligibility.eligible
    var eligibilityError: (any Error)?
    var eligibilityGate: ScreenFixtureGate?
    init() { (eligibilityStream, eligibilityUpdates) = AsyncThrowingStream.makeStream() }
    func eligibility() async throws -> AsyncThrowingStream<AppResizeEligibility, any Error> {
        guard let stream = eligibilityStream else { throw ScreenFixtureError.stream }
        eligibilityStream = nil
        await eligibilityGate?.hold()
        if let eligibilityError { throw eligibilityError }
        eligibilityUpdates.yield(initialEligibility)
        return stream
    }
    func start(size: CGSize, cornerRadius: CGFloat) async throws -> any AppResizeSession { assertion }
}

@MainActor
private final class ScreenResizeFixtureSession: AppResizeSession {
    let displayUniqueID = "dedicated-non-primary-display"
    var geometry = AppResizeGeometry(minimumSize: CGSize(width: 200, height: 200), maximumSize: CGSize(width: 800, height: 1000), preferredSize: CGSize(width: 400, height: 600), resolvedSize: CGSize(width: 400, height: 600), cornerRadius: 12)
    private let stream: AsyncThrowingStream<AppResizeGeometry, any Error>
    private let continuation: AsyncThrowingStream<AppResizeGeometry, any Error>.Continuation
    private var invalidation: CheckedContinuation<Void, Never>?
    let invalidationReturns = AsyncStream<Void>.makeStream()
    private(set) var invalidated = false
    let adjusted = AsyncStream<CGSize>.makeStream()
    var adjustmentError: (any Error)?
    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
    func updates() throws -> AsyncThrowingStream<AppResizeGeometry, any Error> { stream }
    func adjust(size: CGSize, cornerRadius: CGFloat) async throws {
        if let adjustmentError { throw adjustmentError }
        adjusted.continuation.yield(size)
    }
    func emit(size: CGSize) { geometry.resolvedSize = size; continuation.yield(geometry) }
    func failUpdates(_ error: any Error) { continuation.finish(throwing: error) }
    func awaitInvalidation() async throws {
        defer { invalidationReturns.continuation.yield(()) }
        if !invalidated { await withCheckedContinuation { invalidation = $0 } }
    }
    func invalidate() throws {
        invalidated = true
        continuation.finish()
        invalidation?.resume(); invalidation = nil
    }
    func guestInvalidates() { try? invalidate() }
}

@MainActor
private final class ScreenResizeRecordingHandle: RemoteScreenRecordingHandle {
    var failStop = false
    var stopGate: ScreenFixtureGate?
    private(set) var stops = 0
    func stop() async throws -> RemoteDeviceRecording {
        stops += 1
        await stopGate?.hold()
        if failStop { throw ScreenFixtureError.cleanup }
        return RemoteDeviceRecording(data: Data([1]), duration: 3, codec: "fixture")
    }
}

@MainActor
private final class ScreenFixtureGate {
    private var entered = false
    private var entering: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    func hold() async {
        await withCheckedContinuation {
            release = $0; signal()
        }
    }
    func signal() { entered = true; entering?.resume(); entering = nil }
    func wait() async { if !entered { await withCheckedContinuation { entering = $0 } } }
    func wait(timeout: Duration) async throws {
        let deadline = Task {
            try await Task.sleep(for: timeout)
            entering?.resume(); entering = nil
        }
        defer { deadline.cancel() }
        await wait()
        try #require(entered, "The operation did not reach the fixture before the deadline")
    }
    func resume() { release?.resume(); release = nil }
}

@MainActor
private final class ScreenFixtureResource {
    var failRelease = false
    private(set) var released = false
    func release() throws {
        if failRelease { throw ScreenFixtureError.cleanup }
        released = true
    }
}
