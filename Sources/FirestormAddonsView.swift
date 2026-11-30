import AppKit

@MainActor
final class FirestormAddonsView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private struct Page {
        let number: Int
        let items: [FirestormAddon]
    }

    private enum InstallNotice {
        case installing(String)
        case installed(String)
        case failed(String, Error)
        case removed(String)
        case removalFailed(String, Error)
    }

    private let service = FirestormAddonService()
    private let heading = NSTextField(labelWithString: "")
    private let search = NSSearchField()
    private let searchButton = NSButton()
    private let spinner = NSProgressIndicator()
    private let catalogNotice = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("addonName"))
    private let authorColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("addonAuthor"))
    private let statusColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("addonStatus"))
    private let previous = NSButton()
    private let pageNumber = NSTextField(labelWithString: "")
    private let next = NSButton()
    private let addonTitle = NSTextField(labelWithString: "")
    private let addonDescription = NSTextField(wrappingLabelWithString: "")
    private let addonDownloads = NSTextField(labelWithString: "")
    private let installButton = NSButton()
    private let removeButton = NSButton()
    private let installHint = NSTextField(wrappingLabelWithString: "")
    private let installStatus = NSTextField(wrappingLabelWithString: "")

    private var attemptedLoad = false
    private var request: URLSessionDataTask?
    private var requestID = UUID()
    private var searchQuery = ""
    private var page: Page?
    private var loading = false
    private var catalogError: Error?
    private var installationAvailable = false
    private var installedIDs: Set<Int>?
    private var modifying = false
    private var installNotice: InstallNotice?
    var installAddon: ((FirestormAddon, @escaping (Result<[String], Error>) -> Void) -> Void)? {
        didSet { renderSelection() }
    }
    var removeAddon: ((FirestormAddon, @escaping (Result<Bool, Error>) -> Void) -> Void)? {
        didSet { renderSelection() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureControls()

        let searchRow = makeRow([search, searchButton, spinner])
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table

        let navigation = makeRow([previous, pageNumber, next])
        let details = makeColumn([addonTitle, addonDescription, makeRow([addonDownloads, installButton, removeButton]),
                                  installHint, installStatus], spacing: 6)
        let card = Surface(NSColor(calibratedRed: 0.09, green: 0.106, blue: 0.14, alpha: 1), radius: 12)
        pin(details, inside: card, insets: 12)

        let contents = makeColumn([heading, searchRow, catalogNotice, scroll, navigation, card], spacing: 9)
        pin(contents, inside: self)
        NSLayoutConstraint.activate([
            searchRow.widthAnchor.constraint(equalTo: contents.widthAnchor),
            catalogNotice.widthAnchor.constraint(equalTo: contents.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: contents.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
            card.widthAnchor.constraint(equalTo: contents.widthAnchor),
            addonTitle.widthAnchor.constraint(equalTo: details.widthAnchor),
            addonDescription.widthAnchor.constraint(equalTo: details.widthAnchor),
            installHint.widthAnchor.constraint(equalTo: details.widthAnchor),
            installStatus.widthAnchor.constraint(equalTo: details.widthAnchor),
        ])
        refreshLocalization()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { request?.cancel() }

    func loadIfNeeded() {
        guard !attemptedLoad else { return }
        load(page: 0, query: "")
    }

    func setInstallationAvailable(_ available: Bool) {
        guard installationAvailable != available else { return }
        installationAvailable = available
        renderSelection()
    }

    func setInstalledAddons(_ ids: Set<Int>?) {
        guard installedIDs != ids else { return }
        installedIDs = ids
        reloadInstalledColumn()
        renderSelection()
    }

    func clearOperationNotice() {
        installNotice = nil
        renderSelection()
    }

    private func reloadInstalledColumn() {
        let count = table.numberOfRows
        guard count > 0, let column = table.tableColumns.firstIndex(of: statusColumn) else { return }
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<count), columnIndexes: IndexSet(integer: column))
    }

    func refreshLocalization() {
        heading.stringValue = L("Firestorm add-ons")
        table.setAccessibilityLabel(L("Firestorm add-ons"))
        search.placeholderString = L("Search add-ons")
        search.setAccessibilityLabel(L("Search add-ons"))
        searchButton.title = L("Search")
        nameColumn.title = L("Add-on")
        authorColumn.title = L("Author")
        statusColumn.title = L("Status")
        previous.title = L("Previous page")
        next.title = L("Next page")
        removeButton.title = L("Remove add-on…")
        reloadInstalledColumn()
        renderCatalog()
        renderSelection()
    }

    private func configureControls() {
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        search.target = self
        search.action = #selector(searchCatalog)
        search.sendsWholeSearchString = true
        search.sendsSearchStringImmediately = false
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchButton.target = self
        searchButton.action = #selector(searchCatalog)
        previous.target = self
        previous.action = #selector(previousPage)
        next.target = self
        next.action = #selector(nextPage)
        installButton.target = self
        installButton.action = #selector(installSelectedAddon)
        removeButton.target = self
        removeButton.action = #selector(removeSelectedAddon)
        for button in [searchButton, previous, next, installButton, removeButton] {
            button.bezelStyle = .rounded
        }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for label in [catalogNotice, installHint, installStatus] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.maximumNumberOfLines = 2
        }
        installStatus.isSelectable = true
        addonTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        addonTitle.lineBreakMode = .byTruncatingTail
        addonTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addonDescription.font = .systemFont(ofSize: 12)
        addonDescription.maximumNumberOfLines = 3
        addonDescription.isSelectable = true
        addonDescription.cell?.truncatesLastVisibleLine = true
        addonDownloads.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        addonDownloads.textColor = .secondaryLabelColor
        pageNumber.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        pageNumber.textColor = .secondaryLabelColor
        nameColumn.width = 420
        authorColumn.width = 175
        statusColumn.width = 105
        nameColumn.minWidth = 150
        authorColumn.minWidth = 120
        statusColumn.minWidth = 95
        table.addTableColumn(nameColumn)
        table.addTableColumn(authorColumn)
        table.addTableColumn(statusColumn)
        table.headerView = NSTableHeaderView()
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.autoresizingMask = [.width]
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = false
        table.rowHeight = 25
        table.delegate = self
        table.dataSource = self
    }

    private func makeRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.detachesHiddenViews = true
        return row
    }

    private func makeColumn(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let column = NSStackView(views: views)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = spacing
        column.detachesHiddenViews = true
        return column
    }

    private func pin(_ child: NSView, inside parent: NSView, insets: CGFloat = 0) {
        parent.addSubview(child)
        child.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets),
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: insets),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets),
        ])
    }

    @objc private func searchCatalog() {
        load(page: 0, query: search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @objc private func previousPage() {
        guard !loading, let page, page.number > 0 else { return }
        load(page: page.number - 1, query: searchQuery)
    }

    @objc private func nextPage() {
        guard !loading, let page, !page.items.isEmpty else { return }
        load(page: page.number + 1, query: searchQuery)
    }

    private func load(page number: Int, query: String) {
        attemptedLoad = true
        requestID = UUID()
        let generation = requestID
        request?.cancel()
        if searchQuery != query {
            page = nil
            table.reloadData()
        }
        searchQuery = query
        loading = true
        catalogError = nil
        renderCatalog()
        renderSelection()
        request = service.list(search: query, page: number) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.requestID == generation else { return }
                self.request = nil
                self.loading = false
                switch result {
                case .success(let items):
                    let selectedID = self.selectedAddon?.id
                    self.page = Page(number: number, items: items)
                    self.table.reloadData()
                    if !items.isEmpty {
                        let row = items.firstIndex { $0.id == selectedID } ?? 0
                        self.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                        self.table.scrollRowToVisible(row)
                    }
                case .failure(let error):
                    self.catalogError = error
                }
                self.renderCatalog()
                self.renderSelection()
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        page?.items.count ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let items = page?.items, items.indices.contains(row) else { return nil }
        let item = items[row]
        let text: String
        if tableColumn === nameColumn { text = item.title }
        else if tableColumn === authorColumn { text = item.author }
        else { text = installedIDs?.contains(item.id) == true ? L("Installed") : "" }
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: tableColumn.identifier, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = tableColumn.identifier
            let title = NSTextField(labelWithString: "")
            title.font = .systemFont(ofSize: 12)
            title.lineBreakMode = .byTruncatingTail
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(title)
            cell.textField = title
            title.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                title.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                title.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        cell.textField?.stringValue = text
        cell.toolTip = text
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        renderSelection()
    }

    private var selectedAddon: FirestormAddon? {
        let row = table.selectedRow
        guard let items = page?.items, items.indices.contains(row) else { return nil }
        return items[row]
    }

    private func renderCatalog() {
        previous.isEnabled = !loading && (page?.number ?? 0) > 0
        next.isEnabled = !loading && !(page?.items.isEmpty ?? true)
        pageNumber.stringValue = page.map { LF("Page %@", String($0.number + 1)) } ?? ""
        if loading {
            spinner.startAnimation(nil)
            catalogNotice.stringValue = L("Loading add-ons…")
        } else {
            spinner.stopAnimation(nil)
            if let catalogError { catalogNotice.stringValue = LF("Could not load add-ons. %@", catalogError.localizedDescription) }
            else if attemptedLoad && (page?.items.isEmpty ?? true) { catalogNotice.stringValue = L("No add-ons found.") }
            else { catalogNotice.stringValue = "" }
        }
        catalogNotice.textColor = catalogError == nil ? .secondaryLabelColor : .systemRed
        catalogNotice.isHidden = catalogNotice.stringValue.isEmpty
    }

    private func renderSelection() {
        let addon = selectedAddon
        addonTitle.stringValue = addon?.title ?? L("Select an add-on")
        addonTitle.toolTip = addon?.title
        addonDescription.stringValue = addon?.description ?? ""
        addonDescription.toolTip = addon?.description
        addonDescription.isHidden = addonDescription.stringValue.isEmpty
        if let addon {
            let downloads = addon.downloads.formatted(.number.locale(Locale(identifier: LauncherLocalization.language)))
            addonDownloads.stringValue = LF("%@ downloads", downloads)
        } else {
            addonDownloads.stringValue = ""
        }
        addonDownloads.isHidden = addon == nil
        let installed = addon.map { installedIDs?.contains($0.id) == true } ?? false
        let canModify = addon != nil && installationAvailable && installedIDs != nil && !loading && !modifying
        installButton.title = installed ? L("Installed") : L("Install add-on")
        installButton.isEnabled = canModify && !installed && installAddon != nil
        removeButton.isHidden = !installed
        removeButton.isEnabled = canModify && installed && removeAddon != nil
        installHint.stringValue = L("Choose a client and close World of Warcraft to manage add-ons.")
        installHint.isHidden = installationAvailable || modifying
        installStatus.textColor = .secondaryLabelColor
        switch installNotice {
        case .installing(let title):
            installStatus.stringValue = LF("Installing %@…", title)
        case .installed(let title):
            installStatus.stringValue = LF("Installed %@.", title)
        case .failed(let title, let error):
            installStatus.textColor = .systemRed
            installStatus.stringValue = LF("Could not install %@. %@", title, error.localizedDescription)
        case .removed(let title):
            installStatus.stringValue = LF("Moved %@ to the Trash.", title)
        case .removalFailed(let title, let error):
            installStatus.textColor = .systemRed
            installStatus.stringValue = LF("Could not remove %@. %@", title, error.localizedDescription)
        case nil:
            installStatus.stringValue = ""
        }
        installStatus.isHidden = installStatus.stringValue.isEmpty
    }

    @objc private func installSelectedAddon() {
        guard installationAvailable, !loading, !modifying, let addon = selectedAddon,
              installedIDs?.contains(addon.id) == false, let installAddon else { return }
        modifying = true
        installNotice = .installing(addon.title)
        renderSelection()
        installAddon(addon) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.modifying = false
                switch result {
                case .success: self.installNotice = .installed(addon.title)
                case .failure(let error): self.installNotice = .failed(addon.title, error)
                }
                self.renderSelection()
            }
        }
    }

    @objc private func removeSelectedAddon() {
        guard installationAvailable, !loading, !modifying, let addon = selectedAddon,
              installedIDs?.contains(addon.id) == true, let removeAddon else { return }
        modifying = true
        clearOperationNotice()
        removeAddon(addon) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.modifying = false
                switch result {
                case .success(true): self.installNotice = .removed(addon.title)
                case .success(false): break
                case .failure(let error): self.installNotice = .removalFailed(addon.title, error)
                }
                self.renderSelection()
            }
        }
    }
}
