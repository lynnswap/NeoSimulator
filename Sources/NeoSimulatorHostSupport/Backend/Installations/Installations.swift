import Foundation
import NeoSimulatorDeviceIO
import NeoSimulatorKit

extension XcodeInstallation {
    package var deviceHubApplicationURL: URL {
        applicationURL.appendingPathComponent(
            ToolConstants.deviceHubPath,
            isDirectory: true
        )
    }
}

package struct NeoHostInstallation: Equatable, Sendable {
    package let applicationURL: URL
}

package enum ResolvedHost: Equatable, Sendable {
    case neo(NeoHostInstallation)
    case deviceHub

    package var mode: SimulatorHost {
        switch self {
        case .neo:
            .neo
        case .deviceHub:
            .deviceHub
        }
    }
}
