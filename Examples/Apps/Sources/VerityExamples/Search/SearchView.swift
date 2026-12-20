#if canImport(SwiftUI)
    import SwiftUI
    import Verity

    /// SwiftUI front end for ``SearchMachine``. The view holds no logic of its own: it renders state and
    /// sends intents.
    public struct SearchView: View {
        private let viewModel: ViewModel<SearchMachine>

        public init(viewModel: ViewModel<SearchMachine>) {
            self.viewModel = viewModel
        }

        public var body: some View {
            NavigationStack {
                List {
                    ForEach(viewModel.items) { item in
                        Text(item.title)
                            .onAppear {
                                if item.id == viewModel.items.last?.id {
                                    viewModel.send(.reachedEnd)
                                }
                            }
                    }
                    footer
                }
                .overlay { placeholder }
                .searchable(text: viewModel.binding(\.query) { .queryChanged($0) })
                .refreshable {
                    // Suspends until the refresh request has finished, which keeps the spinner up.
                    await viewModel.send(.refresh).wait()
                }
                .navigationTitle("Search")
            }
        }

        @ViewBuilder
        private var footer: some View {
            if viewModel.isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            } else if viewModel.loadMoreFailed {
                Button("Couldn't load more. Try again") {
                    viewModel.send(.reachedEnd)
                }
            }
        }

        @ViewBuilder
        private var placeholder: some View {
            switch viewModel.phase {
            case .idle:
                ContentUnavailableView("Search", systemImage: "magnifyingglass")
            case .debouncing, .searching:
                ProgressView()
            case .empty:
                ContentUnavailableView.search(text: viewModel.query)
            case .failed:
                ContentUnavailableView {
                    Label("Something went wrong", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try again") { viewModel.send(.retry) }
                }
            case .loaded:
                EmptyView()
            }
        }
    }
#endif
