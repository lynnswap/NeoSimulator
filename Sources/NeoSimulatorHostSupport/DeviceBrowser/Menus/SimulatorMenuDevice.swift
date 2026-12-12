import NeoSimulatorKit

package protocol SimulatorMenuDevice {
    associatedtype MenuID
    var menuID: MenuID { get }
    var name: String { get }
    var descriptiveName: String { get }
    var runtimeIdentifier: String { get }
    var runtimeName: String { get }
    var state: SimulatorDeviceState { get }
}

extension SimulatorDeviceSnapshot: SimulatorMenuDevice {
    package var menuID: SimulatorDeviceIdentifier { id }
}

extension SimulatorHostDevice: SimulatorMenuDevice {
    package var menuID: DeviceInventoryID { inventoryID }
}
