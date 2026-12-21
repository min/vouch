#if os(iOS)
    import UIKit
    import Vouch

    /// UIKit front end for ``SearchMachine``, driven by the same view model as ``SearchView``.
    ///
    /// Each `observeState` block re-runs only when a state field it read has changed, so a keystroke
    /// does not re-apply the table snapshot and a new page does not touch the status views.
    public final class SearchViewController: UITableViewController, UISearchResultsUpdating {
        private let viewModel: ViewModel<SearchMachine>
        private let statusLabel = UILabel()
        private let footerSpinner = UIActivityIndicatorView(style: .medium)
        private let retryButton = UIButton(type: .system)

        private lazy var dataSource = UITableViewDiffableDataSource<Int, SearchMachine.Item.ID>(
            tableView: tableView
        ) { [weak self] tableView, indexPath, _ in
            let cell = tableView.dequeueReusableCell(withIdentifier: "item", for: indexPath)
            var content = cell.defaultContentConfiguration()
            content.text = self?.viewModel.items[indexPath.row].title
            cell.contentConfiguration = content
            return cell
        }

        public init(viewModel: ViewModel<SearchMachine>) {
            self.viewModel = viewModel
            super.init(style: .plain)
        }

        @available(*, unavailable)
        public required init?(coder _: NSCoder) {
            nil
        }

        override public func viewDidLoad() {
            super.viewDidLoad()
            title = "Search"
            tableView.register(UITableViewCell.self, forCellReuseIdentifier: "item")

            let search = UISearchController(searchResultsController: nil)
            search.searchResultsUpdater = self
            search.obscuresBackgroundDuringPresentation = false
            navigationItem.searchController = search

            let refresh = UIRefreshControl()
            refresh.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                viewModel.send(.refresh)
                if !viewModel.isRefreshing {
                    refreshControl?.endRefreshing()
                }
            }, for: .valueChanged)
            refreshControl = refresh

            statusLabel.textAlignment = .center
            statusLabel.numberOfLines = 0
            retryButton.addAction(UIAction { [weak self] _ in self?.retryTapped() }, for: .touchUpInside)

            // Three independent observations. `[weak self]` is required: the view controller owns them.
            observeState { [weak self] in self?.renderItems() }
            observeState { [weak self] in self?.renderStatus() }
            observeState { [weak self] in self?.renderFooter() }
        }

        // MARK: Rendering

        private func renderItems() {
            var snapshot = NSDiffableDataSourceSnapshot<Int, SearchMachine.Item.ID>()
            snapshot.appendSections([0])
            snapshot.appendItems(viewModel.items.map(\.id))
            dataSource.apply(snapshot, animatingDifferences: view.window != nil)
        }

        private func renderStatus() {
            let message: String? = switch viewModel.phase {
            case .idle: "Type to search"
            case .debouncing, .searching: "Searching…"
            case .empty: "No results for “\(viewModel.query)”"
            case .failed: "Something went wrong"
            case .loaded: nil
            }
            statusLabel.text = message
            tableView.backgroundView = message == nil ? nil : statusLabel
            if !viewModel.isRefreshing {
                refreshControl?.endRefreshing()
            }
        }

        private func renderFooter() {
            if viewModel.isLoadingMore {
                footerSpinner.startAnimating()
                footerSpinner.frame.size.height = 44
                tableView.tableFooterView = footerSpinner
            } else if viewModel.loadMoreFailed || viewModel.phase == .failed {
                retryButton.setTitle("Try again", for: .normal)
                retryButton.frame.size.height = 44
                tableView.tableFooterView = retryButton
            } else {
                tableView.tableFooterView = nil
            }
        }

        // MARK: Input

        public func updateSearchResults(for searchController: UISearchController) {
            viewModel.send(.queryChanged(searchController.searchBar.text ?? ""))
        }

        override public func tableView(
            _: UITableView,
            willDisplay _: UITableViewCell,
            forRowAt indexPath: IndexPath
        ) {
            if indexPath.row == viewModel.items.count - 1 {
                viewModel.send(.reachedEnd)
            }
        }

        private func retryTapped() {
            viewModel.send(viewModel.phase == .failed ? .retry : .reachedEnd)
        }
    }
#endif
