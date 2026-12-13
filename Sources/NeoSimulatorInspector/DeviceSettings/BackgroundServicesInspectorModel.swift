import NeoSimulatorKit
import NeoSimulatorHostSupport
import Foundation
import Observation
import ObservationBridge
import NeoSimulatorManager

@MainActor @Observable
final class BackgroundServicesInspectorModel: BackgroundServiceEditing, BackgroundServiceListModel {
    enum Content: Equatable {
        case noSelection, multipleSelection, unsupportedDevice
        case simulator(SimulatorContent)
    }
    enum SimulatorContent: Equatable { case unavailableRuntime, stopped, loading, failure(String), services }

    let profiles: ServiceProfileStore
    @ObservationIgnored private let manager: SimulatorManagerModel
    @ObservationIgnored private let selection: ManagerSelection
    @ObservationIgnored private let showProfileSettings: (UUID) -> Void
    /// The store's categories, whose switches change the selected simulator.
    private(set) var categories: [BackgroundServiceCategoryModel] = []
    var query = "" {
        didSet { if query != oldValue { collapsedResults.removeAll() } }
    }
    private var expandedCategories: Set<String> = []
    /// Search opens all matches. Collapsing a result lasts until the query changes.
    private var collapsedResults: Set<String> = []
    @ObservationIgnored private var catalogObservation: PortableObservationTracking.Token?
    var profileEditor: ServiceProfileEditorModel?
    var actionIssue: String?

    init(manager: SimulatorManagerModel, showProfileSettings: @escaping (UUID) -> Void) {
        self.manager = manager
        self.showProfileSettings = showProfileSettings
        selection = manager.selection
        profiles = manager.serviceProfiles
        catalogObservation = withPortableContinuousObservation { [weak self] _ in self?.showCatalog() }
    }

    private func showCatalog() {
        let models = BackgroundServiceCategoryModel.models(
            for: profiles.catalog, custom: profiles.customCategoryIDs, reusing: categories, source: self)
        if !categories.elementsEqual(models, by: ===) { categories = models }
    }

    private var isFiltering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func isExpanded(_ category: BackgroundServiceCategoryModel) -> Bool {
        isFiltering ? !collapsedResults.contains(category.id) : expandedCategories.contains(category.id)
    }

    func setExpanded(_ expanded: Bool, for category: BackgroundServiceCategoryModel) {
        if isFiltering {
            if expanded { collapsedResults.remove(category.id) } else { collapsedResults.insert(category.id) }
        } else {
            if expanded { expandedCategories.insert(category.id) } else { expandedCategories.remove(category.id) }
        }
    }

    private var services: BackgroundServicesState? { selection.device?.backgroundServices }

    var content: Content {
        if selection.count > 1 { return .multipleSelection }
        guard selection.count == 1, let device = selection.device else { return .noSelection }
        guard case .simulator(let simulator) = device.inventory else { return .unsupportedDevice }
        guard simulator.isAvailable else { return .simulator(.unavailableRuntime) }
        guard simulator.state == .booted else { return .simulator(.stopped) }
        // A failed read keeps what was read before, which `issue` says may be out of date.
        if device.backgroundServices.services != nil { return .simulator(.services) }
        if let issue { return .simulator(.failure(issue)) }
        return .simulator(.loading)
    }
    /// The profile controls and the filter belong to a simulator's services, while their page shows.
    var showsAccessories: Bool {
        guard selection.showsServices, case .simulator = content else { return false }
        return true
    }
    var canFilter: Bool { content == .simulator(.services) }
    var holdsChanges: Bool { selection.device.map { !manager.canEditSettings(for: $0.id) } ?? true }
    var serviceState: SimulatorBackgroundServices? { services?.services }
    var issue: String? {
        if case .stale(let reason) = services?.status { reason } else { nil }
    }
    var pendingRestartLabels: Set<String> { services?.pendingRestartLabels ?? [] }
    var selectedProfile: ServiceProfile {
        selection.device.flatMap { profiles.resolvedProfile(for: $0.id) } ?? profiles.allServices
    }
    struct ProfileChoice: Equatable {
        let id: ServiceProfileSelection
        let title: String
    }
    var defaultProfileChoice: ProfileChoice {
        profileChoice(.inheritDefault, title: String(localized: "Use Default: \(profiles.defaultProfile.name)"))
    }
    /// Both built-in profiles stay available even when the simulator follows another default.
    var profileChoices: [ProfileChoice] {
        profiles.availableProfiles.map { profileChoice(.profile($0.id), title: $0.name) }
    }
    private func profileChoice(_ selection: ServiceProfileSelection, title: String) -> ProfileChoice {
        ProfileChoice(
            id: selection,
            title: selection == selectedProfileSelection && hasProfileChanges
                ? String(localized: "\(title) (Modified)") : title)
    }

    var selectedProfileSelection: ServiceProfileSelection {
        get { selection.device.map { profiles.selection(for: $0.id) } ?? .inheritDefault }
        set {
            guard let device = selection.device else { return }
            manager.selectServiceProfile(newValue, for: device.id)
        }
    }
    private var hasConfigurationChanges: Bool {
        guard let device = selection.device, let configuration = profiles.configuration(for: device.id),
            let profile = profiles.resolvedProfile(for: device.id)
        else { return false }
        return configuration != profile.configuration
    }
    var hasProfileChanges: Bool {
        if hasConfigurationChanges { return true }
        guard let device = selection.device, device.canInspectBackgroundServices,
            let current = services?.configuration, let intended = profiles.configuration(for: device.id)
        else { return false }
        let required = serviceState?.platformRequiredLabels ?? []
        return current.disabledLabels.subtracting(required)
            != intended.disabledLabels.subtracting(required)
    }
    var canSaveProfile: Bool {
        !holdsChanges && profiles.issue == nil && hasConfigurationChanges
    }
    var canRevertProfile: Bool {
        guard !holdsChanges, hasProfileChanges, let device = selection.device else { return false }
        return profiles.binding(for: device.id)?.overrides.isEmpty == false
            || profiles.resolvedProfile(for: device.id) != nil
    }

    func openProfileSettings() { showProfileSettings(selectedProfile.id) }

    func saveProfile() {
        guard canSaveProfile, let device = selection.device, let configuration = profiles.configuration(for: device.id)
        else { return }
        let profile = selectedProfile
        if profile.isBuiltIn {
            let editor = ServiceProfileEditorModel(name: "", configuration: configuration)
            editor.save = { [profiles, deviceID = device.id] editor in
                try profiles.create(name: editor.name, configuration: editor.configuration, assigningTo: deviceID)
            }
            profileEditor = editor
        } else {
            do { try profiles.saveChanges(for: device.id) } catch {
                actionIssue = error.localizedDescription
            }
        }
    }
    func revertProfile() {
        guard let device = selection.device else { return }
        manager.revertServiceProfile(for: device.id)
    }
    func setServices(_ targets: [SimulatorBackgroundServiceTarget], enabled: Bool) {
        guard let device = selection.device else { return }
        manager.setBackgroundServices(targets, enabled: enabled, for: device.id)
    }
    func requestRefresh() { selection.device?.revalidate(.backgroundServices) }
}
