import Foundation
import NeoSimulatorKit
import Observation

/// A service list reads the categories of the profile or simulator it edits.
@MainActor
package protocol BackgroundServiceListModel: AnyObject, Observable {
    var categories: [BackgroundServiceCategoryModel] { get }
    var query: String { get set }
}

package struct BackgroundServiceSection: Equatable {
    package let category: BackgroundServiceCategoryModel
    package let items: [BackgroundServiceItem]

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.category === rhs.category && lhs.items.elementsEqual(rhs.items, by: ===)
    }
}

extension BackgroundServiceListModel {
    /// The categories that match the filter, with their services that match it.
    ///
    /// A category shows all its services while nothing is filtered or its name matches, even when it has none, so that
    /// one just added can be selected to add its first service.
    package var sections: [BackgroundServiceSection] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return categories.compactMap { category in
            if term.isEmpty || category.category.name.localizedStandardContains(term) {
                return BackgroundServiceSection(category: category, items: category.items)
            }
            let items = category.items.filter {
                $0.label.localizedStandardContains(term) || $0.detail.localizedStandardContains(term)
            }
            return items.isEmpty ? nil : BackgroundServiceSection(category: category, items: items)
        }
    }
}
