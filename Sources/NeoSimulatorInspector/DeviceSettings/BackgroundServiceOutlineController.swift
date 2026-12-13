import AppKit
import ObservationBridge
import SwiftUI
import NeoSimulatorManager

@MainActor
final class BackgroundServiceOutlineController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let model: BackgroundServicesInspectorModel
    let outline = NSOutlineView()
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            for row in 0..<outline.numberOfRows {
                (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? BackgroundServiceCell)?.controlsEnabled = isEnabled
            }
        }
    }
    private var resultsObservation: PortableObservationTracking.Token?
    private var updatingRows = false
    private var sections: [BackgroundServiceSection] = []
    private let empty = NSHostingView(rootView: ContentUnavailableView.search(text: ""))

    init(model: BackgroundServicesInspectorModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("Service"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.setAccessibilityLabel("Background Services")
        outline.delegate = self
        outline.dataSource = self
        outline.style = .sourceList
        outline.rowHeight = 32
        outline.selectionHighlightStyle = .none
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.autoresizesOutlineColumn = false
        outline.intercellSpacing = NSSize(width: 0, height: 4)
        outline.indentationPerLevel = 14
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = outline
        view = NSView()
        empty.sizingOptions = []
        for child in [scroll, empty] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                child.topAnchor.constraint(equalTo: view.topAnchor),
                child.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        resultsObservation = withPortableContinuousObservation { [weak self] event in
            self?.updateResults(initial: event.kind == .initial)
        }
    }

    private func updateResults(initial: Bool) {
        let previous = sections
        sections = model.sections
        updatingRows = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            if initial { outline.reloadData() }
            else if previous != sections { updateRows(from: previous, to: sections) }
            for section in sections {
                let expanded = model.isExpanded(section.category)
                if expanded != outline.isItemExpanded(section.category) {
                    if expanded { outline.expandItem(section.category) }
                    else { outline.collapseItem(section.category) }
                }
            }
        }
        updatingRows = false
        if sections.isEmpty { empty.rootView = ContentUnavailableView.search(text: model.query) }
        empty.isHidden = !sections.isEmpty
    }

    private func updateRows(from previous: [BackgroundServiceSection],
                            to current: [BackgroundServiceSection]) {
        let oldCategories = previous.map { ObjectIdentifier($0.category) }
        let newCategories = current.map { ObjectIdentifier($0.category) }
        outline.beginUpdates()
        let removed = IndexSet(oldCategories.indices.filter { !newCategories.contains(oldCategories[$0]) })
        let inserted = IndexSet(newCategories.indices.filter { !oldCategories.contains(newCategories[$0]) })
        if !removed.isEmpty { outline.removeItems(at: removed, inParent: nil, withAnimation: []) }
        if !inserted.isEmpty { outline.insertItems(at: inserted, inParent: nil, withAnimation: []) }
        for section in current {
            guard let old = previous.first(where: { $0.category === section.category }) else { continue }
            let oldItems = old.items.map(ObjectIdentifier.init)
            let newItems = section.items.map(ObjectIdentifier.init)
            let oldSet = Set(oldItems)
            let newSet = Set(newItems)
            let removed = IndexSet(oldItems.indices.filter { !newSet.contains(oldItems[$0]) })
            let inserted = IndexSet(newItems.indices.filter { !oldSet.contains(newItems[$0]) })
            if !removed.isEmpty { outline.removeItems(at: removed, inParent: section.category, withAnimation: []) }
            if !inserted.isEmpty { outline.insertItems(at: inserted, inParent: section.category, withAnimation: []) }
        }
        outline.endUpdates()
        // A category that gains its first service or loses its last one changes whether it expands.
        for section in current {
            guard let old = previous.first(where: { $0.category === section.category }),
                old.items.isEmpty != section.items.isEmpty
            else { continue }
            outline.reloadItem(section.category)
        }
    }

    private func items(in category: BackgroundServiceCategoryModel) -> [BackgroundServiceItem] {
        sections.first { $0.category === category }?.items ?? []
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let category = item as? BackgroundServiceCategoryModel { return items(in: category).count }
        return item == nil ? sections.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let category = item as? BackgroundServiceCategoryModel { return items(in: category)[index] }
        return sections[index].category
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? BackgroundServiceCategoryModel).map { !items(in: $0).isEmpty } ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { false }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !updatingRows, let category = notification.userInfo?["NSObject"] as? BackgroundServiceCategoryModel else { return }
        model.setExpanded(true, for: category)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !updatingRows, let category = notification.userInfo?["NSObject"] as? BackgroundServiceCategoryModel else { return }
        model.setExpanded(false, for: category)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("ServiceCell")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? BackgroundServiceCell
            ?? BackgroundServiceCell()
        cell.identifier = identifier
        cell.configure(item: item, showsDetails: false)
        cell.controlsEnabled = isEnabled
        return cell
    }
}
