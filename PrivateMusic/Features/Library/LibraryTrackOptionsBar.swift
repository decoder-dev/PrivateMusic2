import SwiftUI

struct LibraryTrackOptionsBar: View {
    @Binding var sortOrder: LibraryTrackSortOrder
    @Binding var downloadedOnly: Bool
    var showsOfflineFilter: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Menu {
                Picker(L10n.text("library.track_sort.title_label"), selection: $sortOrder) {
                    ForEach(LibraryTrackSortOrder.allCases, id: \.self) { order in
                        Text(L10n.text(order.localizationKey)).tag(order)
                    }
                }
                if showsOfflineFilter {
                    Toggle(L10n.text("library.track_filter.offline"), isOn: $downloadedOnly)
                }
            } label: {
                Label(L10n.text("library.track_options"), systemImage: "line.3.horizontal.decrease.circle")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel(L10n.text("library.track_options"))
            .accessibilityValue(accessibilityValue)
            .accessibilityHint(L10n.text("library.track_options.hint"))

            Text(accessibilityValue)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.bottom, 8)
    }

    private var accessibilityValue: String {
        let sort = L10n.text(sortOrder.localizationKey)
        guard showsOfflineFilter && downloadedOnly else { return sort }
        return "\(sort), \(L10n.text("library.track_filter.offline"))"
    }
}
