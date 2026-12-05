import Darwin
import Foundation
import NeoSimulatorKit

@main
enum CoreDeviceInventoryProbe {
    static func main() async {
        do {
            let inventory = try await LiveDeviceInventory.readCoreDeviceInventory()
            if let issue = inventory.issues.first { throw issue.error }
            print("Read \(inventory.devices.count) remote devices and \(inventory.simulatorMetadata?.count ?? 0) simulator records from CoreDevice.")
        } catch {
            FileHandle.standardError.write(Data("CoreDevice inventory probe failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
