import SwiftUI

/// The empty state is only definitive after every collection page completed.
struct CollectionDetailSearchFooter: View {
    let model: CollectionDetailTrackModel
    let isSearching: Bool
    let resultsAreEmpty: Bool
    let searchingTitle: String
    let loadMore: () -> Void
    let retryPage: () -> Void
    let reload: () -> Void

    @ViewBuilder
    var body: some View {
        if model.isLoading || model.isLoadingMore
            || (isSearching && model.isScanningForSearch) {
            ProgressView(L10n.text(isSearching ? searchingTitle : "loading_more"))
                .frame(maxWidth: .infinity)
                .padding(.vertical, BubbleSpacing.m)
        } else if let error = model.errorMessage {
            retryButton(error, action: reload)
        } else if let error = model.paginationErrorMessage {
            retryButton(error, action: retryPage)
        } else if model.hasMorePages {
            Button(L10n.text("features.load_more"), action: loadMore)
                .frame(maxWidth: .infinity)
        } else if isSearching && resultsAreEmpty {
            EmptyStateView(
                title: "no_results",
                systemImage: "magnifyingglass",
                description: "try_a_different_search_query"
            )
        }
    }

    private func retryButton(_ error: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: BubbleSpacing.xs) {
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Label(L10n.text("action.retry"), systemImage: "arrow.clockwise")
                    .font(.callout)
            }
        }
    }
}
