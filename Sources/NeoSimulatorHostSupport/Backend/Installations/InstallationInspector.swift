import NeoSimulatorDeviceIO
import NeoSimulatorKit
import Foundation

package struct InstallationInspector {
    private let runner: any CommandRunning
    private let fileManager: FileManager
    package let xcodes: XcodeInstallationInspector
    private let rendererApplicationURL: URL
    private let coreSimulatorFrameworkURL: URL
    private let coreDeviceFrameworkURL: URL
    private let signatureValidator: CodeSignatureValidator

    package init(
        runner: any CommandRunning,
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        xcodes: XcodeInstallationInspector? = nil,
        rendererApplicationURL: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Applications/NeoSimulatorRenderer.app", isDirectory: true),
        coreSimulatorFrameworkURL: URL = URL(
            fileURLWithPath: DeviceToolPaths.coreSimulatorFramework,
            isDirectory: true
        ),
        coreDeviceFrameworkURL: URL = URL(
            fileURLWithPath: DeviceToolPaths.coreDeviceFramework,
            isDirectory: true
        ),
        signatureValidator: CodeSignatureValidator = .live
    ) {
        self.runner = runner
        self.fileManager = fileManager
        self.xcodes = xcodes ?? XcodeInstallationInspector(environment: environment)
        self.rendererApplicationURL = rendererApplicationURL
        self.coreSimulatorFrameworkURL = coreSimulatorFrameworkURL.standardizedFileURL
        self.coreDeviceFrameworkURL = coreDeviceFrameworkURL.standardizedFileURL
        self.signatureValidator = signatureValidator
    }

    package nonisolated(nonsending) func validatedTargetXcode(at explicitURL: URL? = nil) async throws -> XcodeInstallation {
        let xcode = try await xcodes.xcodeForUIFrameworks(override: explicitURL)
        try signatureValidator.validateAppleApplication(
            xcode.applicationURL,
            ToolConstants.xcodeBundleIdentifier
        )

        let deviceHubURL = xcode.deviceHubApplicationURL
        let deviceHubInfo = try xcodes.propertyList(
            at: deviceHubURL.appendingPathComponent("Contents/Info.plist")
        )
        guard deviceHubInfo["CFBundleIdentifier"] as? String
                == ToolConstants.deviceHubBundleIdentifier,
              let deviceHubExecutable = deviceHubInfo["CFBundleExecutable"] as? String
        else {
            throw HostOperationError.unavailable(
                "device-hub-bundle",
                "the selected Xcode does not contain the expected Device Hub"
            )
        }
        try signatureValidator.validateAppleApplication(
            deviceHubURL,
            ToolConstants.deviceHubBundleIdentifier
        )
        let deviceHubExecutableURL = deviceHubURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(deviceHubExecutable)
        try requireExecutable(
            at: deviceHubExecutableURL,
            identifier: "device-hub-executable"
        )

        let deviceHubImplementationURL = deviceHubURL
            .appendingPathComponent(ToolConstants.deviceHubImplementationPath)
        try requireExecutable(
            at: deviceHubImplementationURL,
            identifier: "device-hub-implementation"
        )
        try validateFramework(
            at: xcode.applicationURL.appendingPathComponent(
                ToolConstants.deviceKitPath,
                isDirectory: true
            ),
            expectedBundleIdentifier: ToolConstants.deviceKitBundleIdentifier,
            identifier: "device-kit"
        )
        return xcode
    }

    package nonisolated(nonsending) func validatedNeoHost(
        for xcode: XcodeInstallation
    ) async throws -> NeoHostInstallation {
        try validateFramework(
            at: xcode.applicationURL.appendingPathComponent(
                ToolConstants.simulatorKitPath,
                isDirectory: true
            ),
            expectedBundleIdentifier: ToolConstants.simulatorKitBundleIdentifier,
            identifier: "simulator-kit"
        )
        try validateFramework(
            at: xcode.applicationURL.appendingPathComponent(
                ToolConstants.idePlaygroundSimulatorPath,
                isDirectory: true
            ),
            expectedBundleIdentifier: ToolConstants.idePlaygroundSimulatorBundleIdentifier,
            identifier: "ide-playground-simulator"
        )
        try validateFramework(
            at: coreSimulatorFrameworkURL,
            expectedBundleIdentifier: ToolConstants.coreSimulatorBundleIdentifier,
            identifier: "core-simulator"
        )
        try validateAppleExecutable(
            at: coreSimulatorFrameworkURL.appendingPathComponent(DeviceToolPaths.simctlBinary),
            expectedIdentifier: ToolConstants.simctlBundleIdentifier,
            identifier: "simctl"
        )

        try validateFramework(
            at: coreDeviceFrameworkURL,
            expectedBundleIdentifier: ToolConstants.coreDeviceBundleIdentifier,
            identifier: "core-device"
        )
        try validateAppleExecutable(
            at: coreDeviceFrameworkURL.appendingPathComponent(DeviceToolPaths.devicectlBinary),
            expectedIdentifier: ToolConstants.devicectlBundleIdentifier,
            identifier: "devicectl"
        )
        try validateSimulatorCoreDevicePlugin(
            at: coreDeviceFrameworkURL.appendingPathComponent(
                ToolConstants.simulatorCoreDevicePluginPath,
                isDirectory: true
            )
        )

        let applicationURL = neoHostApplicationURL()
        let applicationExecutableURL = try validatedApplicationExecutable(
            at: applicationURL,
            expectedBundleIdentifier: ToolConstants.neoHostBundleIdentifier,
            identifier: "neo-host"
        )
        try await validateNeoHostRuntime(
            executableURL: applicationExecutableURL,
            xcode: xcode
        )

        return NeoHostInstallation(applicationURL: applicationURL)
    }

    package func neoHostApplicationURL() -> URL {
        URL(fileURLWithPath: rendererApplicationURL.resolvingSymlinksInPath().standardizedFileURL.path, isDirectory: true)
    }

    private func validatedApplicationExecutable(
        at applicationURL: URL,
        expectedBundleIdentifier: String,
        identifier: String
    ) throws -> URL {
        let infoURL = applicationURL.appendingPathComponent("Contents/Info.plist")
        guard fileManager.isReadableFile(atPath: infoURL.path) else {
            throw HostOperationError.unavailable(
                "\(identifier)-bundle",
                "missing application bundle at \(applicationURL.path)"
            )
        }
        let info = try xcodes.propertyList(at: infoURL)
        guard info["CFBundleIdentifier"] as? String == expectedBundleIdentifier,
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty
        else {
            throw HostOperationError.unavailable(
                "\(identifier)-bundle",
                "\(applicationURL.path) is not the expected \(expectedBundleIdentifier) application"
            )
        }
        let executableURL = applicationURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executable)
        try requireExecutable(
            at: executableURL,
            identifier: "\(identifier)-executable"
        )
        return executableURL
    }

    private func validateFramework(
        at frameworkURL: URL,
        expectedBundleIdentifier: String,
        identifier: String
    ) throws {
        let infoURL = frameworkURL.appendingPathComponent(
            "Versions/A/Resources/Info.plist"
        )
        guard fileManager.isReadableFile(atPath: infoURL.path) else {
            throw HostOperationError.unavailable(
                "\(identifier)-bundle",
                "missing framework bundle at \(frameworkURL.path)"
            )
        }
        let info = try xcodes.propertyList(at: infoURL)
        guard info["CFBundleIdentifier"] as? String == expectedBundleIdentifier,
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty
        else {
            throw HostOperationError.unavailable(
                "\(identifier)-bundle",
                "\(frameworkURL.path) is not the expected \(expectedBundleIdentifier) framework"
            )
        }
        try signatureValidator.validateAppleCode(
            frameworkURL,
            expectedBundleIdentifier
        )

        let executableURL = frameworkURL
            .appendingPathComponent("Versions/A", isDirectory: true)
            .appendingPathComponent(executable)
        try requireExecutable(
            at: executableURL,
            identifier: "\(identifier)-executable"
        )
    }

    private func validateSimulatorCoreDevicePlugin(at pluginURL: URL) throws {
        let infoURL = pluginURL.appendingPathComponent("Contents/Info.plist")
        guard fileManager.isReadableFile(atPath: infoURL.path) else {
            throw HostOperationError.unavailable(
                "simulator-core-device-plugin-bundle",
                "missing plugin bundle at \(pluginURL.path)"
            )
        }
        let info = try xcodes.propertyList(at: infoURL)
        guard info["CFBundleIdentifier"] as? String
                == ToolConstants.simulatorCoreDevicePluginBundleIdentifier,
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty
        else {
            throw HostOperationError.unavailable(
                "simulator-core-device-plugin-bundle",
                "\(pluginURL.path) is not the expected \(ToolConstants.simulatorCoreDevicePluginBundleIdentifier) plugin"
            )
        }
        try signatureValidator.validateAppleCode(
            pluginURL,
            ToolConstants.simulatorCoreDevicePluginBundleIdentifier
        )

        let executableURL = pluginURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executable)
        try requireExecutable(
            at: executableURL,
            identifier: "simulator-core-device-plugin-executable"
        )
    }

    private func validateAppleExecutable(
        at executableURL: URL,
        expectedIdentifier: String,
        identifier: String
    ) throws {
        try requireExecutable(at: executableURL, identifier: identifier)
        try signatureValidator.validateAppleCode(
            executableURL,
            expectedIdentifier
        )
    }

    private nonisolated(nonsending) func validateNeoHostRuntime(
        executableURL: URL,
        xcode: XcodeInstallation
    ) async throws {
        let output = try await runner.runCancellable(SystemCommand(
            executable: executableURL,
            arguments: [
                "--validate-runtime",
                "--xcode",
                xcode.applicationURL.path,
            ],
            policy: .cancellable
        ))
        guard output.terminationStatus == 0 else {
            let detail = if !output.stderrText.isEmpty {
                output.stderrText
            } else if !output.stdoutText.isEmpty {
                output.stdoutText
            } else {
                "exit status \(output.terminationStatus)"
            }
            throw HostOperationError.unavailable(
                "neo-host-runtime",
                "NeoSimulator rejected Xcode \(xcode.version) build \(xcode.buildVersion): \(detail)"
            )
        }
    }

    private func requireExecutable(at url: URL, identifier: String) throws {
        guard fileManager.isExecutableFile(atPath: url.path) else {
            throw HostOperationError.unavailable(
                identifier,
                "missing executable at \(url.path)"
            )
        }
    }

}
