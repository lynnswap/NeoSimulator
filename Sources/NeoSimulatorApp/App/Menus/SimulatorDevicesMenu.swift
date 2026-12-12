import NeoSimulatorKit
import NeoSimulatorHostSupport
import AppKit
import NeoSimulatorManager

@MainActor
final class SimulatorDevicesMenu: NSMenu, NSMenuDelegate {
    private let model: SimulatorManagerModel

    private let hasWindow: (DeviceInventoryID) -> Bool

    init(model: SimulatorManagerModel, title: String, hasWindow: @escaping (DeviceInventoryID) -> Bool) {
        self.hasWindow = hasWindow
        self.model = model
        super.init(title: title)
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items = SimulatorDeviceMenu.items(for: model.devices, hasWindow: hasWindow,
                                               action: #selector(openDevice(_:)), target: self)
        if menu.items.isEmpty {
            let item = NSMenuItem(title: model.isBusy ? model.activity : "No Simulators", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
    }

    @objc private func openDevice(_ sender: NSMenuItem) {
        guard let identifier = sender.representedObject as? DeviceInventoryID else { return }
        model.openDevice(identifier)
    }
}
