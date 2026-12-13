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
        case updating(String)
        case updated(String)
        case updateFailed(String, Error)
        case updatingAll
        case updatedAll(Int)
        case updateAllFailed(Error)
        case restoring(String)
        case restored(String)
        case restoreFailed(String, Error)
        case removed(String)
        case removalFailed(String, Error)
    }

    private let service = FirestormAddonService()
    private let heading = NSTextField(labelWithString: "")
    private let scope = NSSegmentedControl()
    private let search = NSSearchField()
    private let searchButton = NSButton()
    private let spinner = NSProgressIndicator()
    private let checkButton = NSButton()
    private let updateAllButton = NSButton()
    private let updateSummary = NSTextField(wrappingLabelWithString: "")
    private let catalogNotice = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("addonName"))
    private let authorColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("addonAuthor"))
    private let statusColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("addonStatus"))
    private let previous = NSButton()
    private let pageNumber = NSTextField(labelWithString: "")
    private let next = NSButton()
    private let navigation = NSStackView()
    private let addonTitle = NSTextField(labelWithString: "")
    private let addonDescription = NSTextField(wrappingLabelWithString: "")
    private let addonVersions = NSTextField(wrappingLabelWithString: "")
    private let addonDownloads = NSTextField(labelWithString: "")
    private let installButton = NSButton()
    private let removeButton = NSButton()
    private let restoreButton = NSButton()
    private let installHint = NSTextField(wrappingLabelWithString: "")
    private let installStatus = NSTextField(wrappingLabelWithString: "")

    private var attemptedLoad = false
    private var request: URLSessionDataTask?
    private var requestID = UUID()
    private var searchQuery = ""
    private var page: Page?
    private var loading = false
    private var catalogError: Error?
    private var inventoryError: String?
    private var installationAvailable = false
    private var installedInventory: [Int: FirestormInstalledAddons.Installed]?
    private var lastInventory: [Int: FirestormInstalledAddons.Installed] = [:]
    private var addonBackups: [Int: FirestormAddonBackups.Backup] = [:]
    private var externalSnapshot: AddonUpdateMonitor.Snapshot?
    private var installationIdentity: String?
    private var knownAddons: [Int: FirestormAddon] = [:]
    private var packages: [Int: FirestormAddonPackage] = [:]
    private var packageErrors: [Int: String] = [:]
    private var updateRequests: [Int: URLSessionDataTask] = [:]
    private var titleRequest: URLSessionDataTask?
    private var titleCheckActive = false
    private var pendingTitleChecks: [[Int]] = []
    private var updateGeneration = UUID()
    private var operationGeneration = UUID()
    private var pendingChecks: [Int] = []
    private var activeChecks = Set<Int>()
    private var checking = false
    private var attemptedUpdateCheck = false
    private var modifying = false
    private var installNotice: InstallNotice?

    var installAddon: ((FirestormAddon, @escaping (Result<[String], Error>) -> Void) -> Void)? {
        didSet { renderSelection() }
    }
    var removeAddon: ((FirestormAddon, @escaping (Result<Bool, Error>) -> Void) -> Void)? {
        didSet { renderSelection() }
    }
    var updateAddon: ((FirestormAddon, FirestormAddonPackage, @escaping (Result<[String], Error>) -> Void) -> Void)? {
        didSet { renderSelection() }
    }
    var updateAllAddons: (([(FirestormAddon, FirestormAddonPackage)], @escaping (Result<Int, Error>) -> Void) -> Void)? {
        didSet { renderUpdates() }
    }
    var restoreAddon: ((FirestormAddon, FirestormAddonBackups.Backup, @escaping (Result<[String], Error>) -> Void) -> Void)? {
        didSet { renderSelection() }
    }
    /// When supplied, the controller owns background/manual checks and their
    /// cache. The Installed screen consumes the same results as the badge.
    var checkUpdates: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureControls()

        let header = makeRow([heading, scope])
        let searchRow = makeRow([search, searchButton, spinner])
        let updateRow = makeRow([checkButton, updateAllButton])
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table

        navigation.orientation = .horizontal
        navigation.alignment = .centerY
        navigation.spacing = 8
        [previous, pageNumber, next].forEach { navigation.addArrangedSubview($0) }
        let details = makeColumn([addonTitle, addonDescription, addonVersions, addonDownloads,
                                  makeRow([installButton, removeButton, restoreButton]), installHint, installStatus], spacing: 6)
        let card = Surface(NSColor(calibratedRed: 0.09, green: 0.106, blue: 0.14, alpha: 1), radius: 12)
        pin(details, inside: card, insets: 12)

        let contents = makeColumn([header, searchRow, updateRow, catalogNotice, updateSummary, scroll, navigation, card], spacing: 9)
        pin(contents, inside: self)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: contents.widthAnchor),
            searchRow.widthAnchor.constraint(equalTo: contents.widthAnchor),
            catalogNotice.widthAnchor.constraint(equalTo: contents.widthAnchor),
            updateSummary.widthAnchor.constraint(equalTo: contents.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: contents.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
            card.widthAnchor.constraint(equalTo: contents.widthAnchor),
            addonTitle.widthAnchor.constraint(equalTo: details.widthAnchor),
            addonDescription.widthAnchor.constraint(equalTo: details.widthAnchor),
            addonVersions.widthAnchor.constraint(equalTo: details.widthAnchor),
            installHint.widthAnchor.constraint(equalTo: details.widthAnchor),
            installStatus.widthAnchor.constraint(equalTo: details.widthAnchor),
        ])
        refreshLocalization()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit {
        request?.cancel()
        titleRequest?.cancel()
        updateRequests.values.forEach { $0.cancel() }
    }

    func loadIfNeeded() {
        if !showingInstalled, !attemptedLoad { load(page: 0, query: "") }
        startInitialUpdateCheckIfNeeded()
    }

    func setInstallationAvailable(_ available: Bool) {
        guard installationAvailable != available else { return }
        installationAvailable = available
        renderUpdates()
        renderSelection()
    }

    /// A stable client identity is required even when two clients have the same IDs.
    /// A nil inventory means a scan is pending; it must not erase useful metadata
    /// for the same installation or resurrect a previous client's callbacks.
    func setInstalledAddons(_ inventory: [Int: FirestormInstalledAddons.Installed]?, identity: String?) {
        let selectedID = selectedAddon?.id
        if installationIdentity != identity {
            installationIdentity = identity
            inventoryError = nil
            cancelUpdateChecks()
            operationGeneration = UUID()
            packages.removeAll()
            packageErrors.removeAll()
            lastInventory.removeAll()
            addonBackups.removeAll()
            externalSnapshot = nil
            attemptedUpdateCheck = false
            modifying = false
            installNotice = nil
        }
        installedInventory = inventory
        if let inventory {
            inventoryError = nil
            if inventory != lastInventory {
                cancelUpdateChecks()
                let changed = Set(lastInventory.keys).union(inventory.keys).filter { lastInventory[$0] != inventory[$0] }
                for id in changed {
                    packages[id] = nil
                    packageErrors[id] = nil
                }
                lastInventory = inventory
                // The user can explicitly check again after a changed installation.
                // Entering Installed later also performs one fresh metadata pass.
                attemptedUpdateCheck = false
            }
        } else if identity == nil {
            lastInventory.removeAll()
            packages.removeAll()
            packageErrors.removeAll()
        }
        reloadTable(selecting: selectedID)
        renderCatalog()
        renderUpdates()
        renderSelection()
        startInitialUpdateCheckIfNeeded()
    }

    func setAddonBackups(_ backups: [Int: FirestormAddonBackups.Backup]) {
        let selectedID = selectedAddon?.id
        addonBackups = backups.filter { $0.key == $0.value.addonID }
        reloadTable(selecting: selectedID)
        renderCatalog()
        renderSelection()
    }

    func applyUpdateSnapshot(_ snapshot: AddonUpdateMonitor.Snapshot) {
        guard snapshot.identity == installationIdentity, snapshot.inventory == lastInventory else { return }
        cancelUpdateChecks()
        externalSnapshot = snapshot
        packages = snapshot.packages
        packageErrors = snapshot.errors
        checking = snapshot.isChecking
        attemptedUpdateCheck = snapshot.checkedAt != nil || snapshot.isChecking || !snapshot.packages.isEmpty || !snapshot.errors.isEmpty
        table.reloadData()
        renderCatalog()
        renderUpdates()
        renderSelection()
    }

    func setInventoryError(_ message: String?) {
        inventoryError = message
        if message != nil {
            cancelUpdateChecks()
            attemptedUpdateCheck = false
        }
        renderCatalog()
        renderUpdates()
        renderSelection()
    }

    func clearOperationNotice() {
        installNotice = nil
        renderSelection()
    }

    func refreshLocalization() {
        heading.stringValue = L("Firestorm add-ons")
        scope.setLabel(L("Catalog"), forSegment: 0)
        scope.setLabel(L("Installed add-ons"), forSegment: 1)
        scope.setAccessibilityLabel(L("Add-on list"))
        table.setAccessibilityLabel(L("Firestorm add-ons"))
        search.placeholderString = L("Search add-ons")
        search.setAccessibilityLabel(L("Search add-ons"))
        searchButton.title = L("Search")
        nameColumn.title = L("Add-on")
        authorColumn.title = showingInstalled ? L("Installed version") : L("Author")
        statusColumn.title = L("Status")
        previous.title = L("Previous page")
        next.title = L("Next page")
        removeButton.title = L("Remove add-on…")
        restoreButton.title = L("Restore add-on…")
        restoreButton.toolTip = L("Restore the saved previous version. Current add-on files will be backed up; settings in WTF are kept.")
        checkButton.title = L("Check for updates")
        updateAllButton.title = L("Update all")
        checkButton.toolTip = L("Check Firestorm's catalog for the installed add-ons. No files are changed.")
        updateAllButton.toolTip = L("Update add-ons with a confirmed newer version. Unknown versions are excluded.")
        table.reloadData()
        renderCatalog()
        renderUpdates()
        renderSelection()
    }

    private func configureControls() {
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        heading.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scope.segmentCount = 2
        scope.trackingMode = .selectOne
        scope.segmentStyle = .rounded
        scope.selectedSegment = 0
        scope.target = self
        scope.action = #selector(changeScope)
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
        restoreButton.target = self
        restoreButton.action = #selector(restoreSelectedAddon)
        checkButton.target = self
        checkButton.action = #selector(checkForUpdates)
        updateAllButton.target = self
        updateAllButton.action = #selector(updateAll)
        for button in [searchButton, previous, next, installButton, removeButton, restoreButton, checkButton, updateAllButton] {
            button.bezelStyle = .rounded
        }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for label in [catalogNotice, updateSummary, addonVersions, installHint, installStatus] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.maximumNumberOfLines = 2
        }
        installHint.maximumNumberOfLines = 3
        installStatus.isSelectable = true
        addonVersions.isSelectable = true
        addonTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        addonTitle.lineBreakMode = .byTruncatingTail
        addonTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addonDescription.font = .systemFont(ofSize: 12)
        addonDescription.maximumNumberOfLines = 2
        addonDescription.isSelectable = true
        addonDescription.cell?.truncatesLastVisibleLine = true
        addonDownloads.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        addonDownloads.textColor = .secondaryLabelColor
        pageNumber.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        pageNumber.textColor = .secondaryLabelColor
        nameColumn.width = 350
        authorColumn.width = 175
        statusColumn.width = 155
        nameColumn.minWidth = 150
        authorColumn.minWidth = 110
        statusColumn.minWidth = 120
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

    private var showingInstalled: Bool { scope.selectedSegment == 1 }

    private var visibleItems: [FirestormAddon] {
        guard showingInstalled else { return page?.items ?? [] }
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return Set(lastInventory.keys).union(addonBackups.keys).map(addonForInstalledID).filter { item in
            query.isEmpty || item.title.localizedCaseInsensitiveContains(query) || String(item.id).contains(query)
        }.sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    private func addonForInstalledID(_ id: Int) -> FirestormAddon {
        if let known = knownAddons[id] { return known }
        let folders = lastInventory[id]?.folders.map(\.lastPathComponent) ?? addonBackups[id]?.moduleNames ?? []
        return FirestormAddon(id: id, title: folders.first ?? LF("Add-on %@", String(id)),
                              description: folders.joined(separator: ", "), author: "", downloads: 0)
    }

    @objc private func changeScope() {
        guard !modifying else { return }
        let selectedID = selectedAddon?.id
        authorColumn.title = showingInstalled ? L("Installed version") : L("Author")
        reloadTable(selecting: selectedID)
        renderCatalog()
        renderSelection()
        if showingInstalled { startInitialUpdateCheckIfNeeded() }
        else {
            let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !attemptedLoad || query != searchQuery { load(page: 0, query: query) }
        }
    }

    @objc private func searchCatalog() {
        guard !modifying else { return }
        if showingInstalled {
            reloadTable()
            renderCatalog()
            renderSelection()
        } else {
            load(page: 0, query: search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    @objc private func previousPage() {
        guard !showingInstalled, !loading, !modifying, let page, page.number > 0 else { return }
        load(page: page.number - 1, query: searchQuery)
    }

    @objc private func nextPage() {
        guard !showingInstalled, !loading, !modifying, let page, !page.items.isEmpty else { return }
        load(page: page.number + 1, query: searchQuery)
    }

    private func load(page number: Int, query: String) {
        attemptedLoad = true
        requestID = UUID()
        let generation = requestID
        request?.cancel()
        let selectedID = selectedAddon?.id
        if searchQuery != query { page = nil }
        searchQuery = query
        loading = true
        catalogError = nil
        reloadTable(selecting: selectedID)
        renderCatalog()
        renderUpdates()
        renderSelection()
        request = service.list(search: query, page: number) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.requestID == generation else { return }
                let selectedID = self.selectedAddon?.id
                self.request = nil
                self.loading = false
                switch result {
                case .success(let items):
                    self.page = Page(number: number, items: items)
                    for item in items { self.knownAddons[item.id] = item }
                    self.reloadTable(selecting: selectedID)
                case .failure(let error): self.catalogError = error
                }
                self.renderCatalog()
                self.renderUpdates()
                self.renderSelection()
            }
        }
    }

    private func reloadTable(selecting id: Int? = nil) {
        let items = visibleItems
        table.reloadData()
        if !items.isEmpty {
            let row = items.firstIndex { $0.id == id } ?? 0
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else { table.deselectAll(nil) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleItems.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let items = visibleItems
        guard let tableColumn, items.indices.contains(row) else { return nil }
        let item = items[row]
        let text: String
        if tableColumn === nameColumn { text = item.title }
        else if tableColumn === authorColumn {
            text = showingInstalled ? installedVersion(for: item.id) : item.author
        } else { text = statusText(for: item.id) }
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
        cell.textField?.textColor = tableColumn === statusColumn && updateStatus(for: item.id) == .updateAvailable ? .systemOrange : .labelColor
        cell.toolTip = tableColumn === statusColumn ? packageErrors[item.id] ?? text : text
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { renderSelection() }

    private var selectedAddon: FirestormAddon? {
        let items = visibleItems
        return items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil
    }

    private func updateStatus(for id: Int) -> FirestormAddonUpdates.Status? {
        guard let installed = installedInventory?[id], let package = packages[id] else { return nil }
        return FirestormAddonUpdates.status(installed: installed, package: package)
    }

    private func installedVersion(for id: Int) -> String {
        guard let installed = lastInventory[id] else { return addonBackups[id] == nil ? "" : L("Not installed") }
        return installed.receipt?.version ?? installed.version ?? L("Unknown")
    }

    private func statusText(for id: Int) -> String {
        guard lastInventory[id] != nil else { return addonBackups[id] == nil ? "" : L("Backup available") }
        if activeChecks.contains(id) || pendingChecks.contains(id) { return L("Checking…") }
        if checking && packages[id] == nil && packageErrors[id] == nil { return L("Checking…") }
        if packageErrors[id] != nil { return L("Check failed") }
        switch updateStatus(for: id) {
        case .current: return L("Up to date")
        case .updateAvailable: return L("Update available")
        case .newerInstalled: return L("Newer version installed")
        case .unknown: return L("Version unknown")
        case nil: return L("Installed")
        }
    }

    private func renderCatalog() {
        navigation.isHidden = showingInstalled
        previous.isEnabled = !loading && !modifying && (page?.number ?? 0) > 0
        next.isEnabled = !loading && !modifying && !(page?.items.isEmpty ?? true)
        searchButton.isEnabled = !modifying && (showingInstalled || !loading)
        scope.isEnabled = !modifying
        pageNumber.stringValue = page.map { LF("Page %@", String($0.number + 1)) } ?? ""
        if loading || checking { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        if showingInstalled {
            catalogNotice.textColor = inventoryError == nil ? .secondaryLabelColor : .systemRed
            if let inventoryError { catalogNotice.stringValue = LF("Could not read installed add-ons. %@", inventoryError) }
            else if installedInventory == nil { catalogNotice.stringValue = installationIdentity == nil ? L("Choose a game client to manage add-ons.") : L("Reading installed add-ons…") }
            else if lastInventory.isEmpty && addonBackups.isEmpty { catalogNotice.stringValue = L("No recognized add-ons installed. Add-ons without a project ID are not listed.") }
            else if lastInventory.isEmpty { catalogNotice.stringValue = L("Saved add-on backups are available to restore.") }
            else if visibleItems.isEmpty { catalogNotice.stringValue = L("No add-ons found.") }
            else { catalogNotice.stringValue = "" }
        } else {
            catalogNotice.textColor = catalogError == nil ? .secondaryLabelColor : .systemRed
            if loading { catalogNotice.stringValue = L("Loading add-ons…") }
            else if let catalogError { catalogNotice.stringValue = LF("Could not load add-ons. %@", catalogError.localizedDescription) }
            else if attemptedLoad && (page?.items.isEmpty ?? true) { catalogNotice.stringValue = L("No add-ons found.") }
            else { catalogNotice.stringValue = "" }
        }
        catalogNotice.isHidden = catalogNotice.stringValue.isEmpty
    }

    private var availableUpdates: [(FirestormAddon, FirestormAddonPackage)] {
        (installedInventory ?? [:]).keys.sorted().compactMap { id in
            guard updateStatus(for: id) == .updateAvailable, let package = packages[id] else { return nil }
            return (addonForInstalledID(id), package)
        }
    }

    private func renderUpdates() {
        let canRetryInventory = installationIdentity != nil && inventoryError != nil && checkUpdates != nil
        checkButton.isEnabled = (installedInventory?.isEmpty == false || canRetryInventory) && !checking && !modifying
        updateAllButton.isEnabled = installationAvailable && !checking && !modifying && !availableUpdates.isEmpty && updateAllAddons != nil
        if checking {
            let total = lastInventory.count
            let completed = externalSnapshot.flatMap { $0.isChecking ? $0.completedCount : nil } ??
                max(0, total - activeChecks.count - pendingChecks.count)
            updateSummary.stringValue = LF("Checking add-ons: %@ of %@…", String(completed), String(total))
        } else if attemptedUpdateCheck, !lastInventory.isEmpty {
            let unknown = lastInventory.keys.filter { updateStatus(for: $0) == .unknown }.count
            let failed = packageErrors.count
            updateSummary.stringValue = LF("Updates: %@ · Unknown versions: %@ · Unavailable: %@", String(availableUpdates.count), String(unknown), String(failed))
        } else { updateSummary.stringValue = "" }
        updateSummary.isHidden = updateSummary.stringValue.isEmpty
        if loading || checking { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private func renderSelection() {
        let addon = selectedAddon
        addonTitle.stringValue = addon?.title ?? L("Select an add-on")
        addonTitle.toolTip = addon?.title
        addonDescription.stringValue = addon?.description ?? ""
        addonDescription.toolTip = addon?.description
        addonDescription.isHidden = addonDescription.stringValue.isEmpty
        if let addon, lastInventory[addon.id] != nil {
            if let error = packageErrors[addon.id] { addonVersions.stringValue = LF("Could not check this add-on. %@", error) }
            else if let package = packages[addon.id] {
                addonVersions.stringValue = LF("Installed: %@ · Catalog: %@", installedVersion(for: addon.id), package.version)
            } else { addonVersions.stringValue = LF("Installed: %@", installedVersion(for: addon.id)) }
        } else if let addon, let backup = addonBackups[addon.id] {
            addonVersions.stringValue = LF("Saved version: %@", backup.version ?? L("Unknown"))
        } else { addonVersions.stringValue = "" }
        addonVersions.isHidden = addonVersions.stringValue.isEmpty
        if let addon, addon.downloads > 0 {
            let downloads = addon.downloads.formatted(.number.locale(Locale(identifier: LauncherLocalization.language)))
            addonDownloads.stringValue = LF("%@ downloads", downloads)
        } else { addonDownloads.stringValue = "" }
        addonDownloads.isHidden = addonDownloads.stringValue.isEmpty
        let installed = addon.map { lastInventory[$0.id] != nil } ?? false
        let canModify = addon != nil && installationAvailable && installedInventory != nil && !modifying
        if installed, let addon {
            switch updateStatus(for: addon.id) {
            case .updateAvailable:
                installButton.title = L("Update add-on")
                installButton.isEnabled = canModify && !checking && updateAddon != nil
            case .unknown:
                installButton.title = L("Install catalog version…")
                installButton.isEnabled = canModify && !checking && updateAddon != nil
            case .current:
                installButton.title = L("Up to date")
                installButton.isEnabled = false
            case .newerInstalled:
                installButton.title = L("Newer version installed")
                installButton.isEnabled = false
            case nil:
                installButton.title = L("Check for updates")
                installButton.isEnabled = installedInventory != nil && !checking && !modifying
            }
        } else {
            installButton.title = L("Install add-on")
            installButton.isEnabled = canModify && !loading && installAddon != nil
        }
        removeButton.isHidden = !installed
        removeButton.isEnabled = canModify && installed && removeAddon != nil
        let backup = addon.flatMap { addonBackups[$0.id] }
        restoreButton.isHidden = backup == nil
        restoreButton.isEnabled = canModify && backup != nil && restoreAddon != nil
        installHint.stringValue = installationAvailable && updateStatus(for: addon?.id ?? 0) == .unknown
            ? L("The installed version cannot be compared reliably. Installing the catalog version requires confirmation; Update all skips it.")
            : L("Choose a client and close World of Warcraft to manage add-ons.")
        installHint.isHidden = (installationAvailable && updateStatus(for: addon?.id ?? 0) != .unknown) || modifying
        installStatus.textColor = .secondaryLabelColor
        switch installNotice {
        case .installing(let title): installStatus.stringValue = LF("Installing %@…", title)
        case .installed(let title): installStatus.stringValue = LF("Installed %@.", title)
        case .failed(let title, let error):
            installStatus.textColor = .systemRed
            installStatus.stringValue = LF("Could not install %@. %@", title, error.localizedDescription)
        case .updating(let title): installStatus.stringValue = LF("Updating %@…", title)
        case .updated(let title): installStatus.stringValue = LF("Updated %@.", title)
        case .updateFailed(let title, let error):
            installStatus.textColor = .systemRed
            installStatus.stringValue = LF("Could not update %@. %@", title, error.localizedDescription)
        case .updatingAll: installStatus.stringValue = L("Updating add-ons…")
        case .updatedAll(let count): installStatus.stringValue = LF("Updated %@ add-ons.", String(count))
        case .updateAllFailed(let error):
            installStatus.textColor = .systemRed
            installStatus.stringValue = LF("Could not update add-ons. %@", error.localizedDescription)
        case .restoring(let title): installStatus.stringValue = LF("Restoring %@…", title)
        case .restored(let title): installStatus.stringValue = LF("Restored %@.", title)
        case .restoreFailed(let title, let error):
            installStatus.textColor = .systemRed
            installStatus.stringValue = LF("Could not restore %@. %@", title, error.localizedDescription)
        case .removed(let title): installStatus.stringValue = LF("Moved %@ to the Trash.", title)
        case .removalFailed(let title, let error):
            installStatus.textColor = .systemRed
            installStatus.stringValue = LF("Could not remove %@. %@", title, error.localizedDescription)
        case nil: installStatus.stringValue = ""
        }
        installStatus.isHidden = installStatus.stringValue.isEmpty
        installStatus.toolTip = installStatus.stringValue
    }

    private func cancelUpdateChecks() {
        updateGeneration = UUID()
        titleRequest?.cancel()
        titleRequest = nil
        titleCheckActive = false
        pendingTitleChecks.removeAll()
        updateRequests.values.forEach { $0.cancel() }
        updateRequests.removeAll()
        activeChecks.removeAll()
        pendingChecks.removeAll()
        checking = false
    }

    private func startInitialUpdateCheckIfNeeded() {
        guard checkUpdates == nil, showingInstalled, !attemptedUpdateCheck, !modifying, installedInventory?.isEmpty == false else { return }
        checkForUpdates()
    }

    @objc private func checkForUpdates() {
        guard !modifying, !checking, installationIdentity != nil else { return }
        if let checkUpdates { checkUpdates(); return }
        guard let inventory = installedInventory, !inventory.isEmpty else { return }
        externalSnapshot = nil
        cancelUpdateChecks()
        attemptedUpdateCheck = true
        checking = true
        packages.removeAll()
        packageErrors.removeAll()
        pendingChecks = inventory.keys.sorted()
        let unresolvedTitles = pendingChecks.filter { knownAddons[$0] == nil }
        pendingTitleChecks = stride(from: 0, to: unresolvedTitles.count, by: 100).map {
            Array(unresolvedTitles[$0..<min($0 + 100, unresolvedTitles.count)])
        }
        scheduleChecks(generation: updateGeneration, identity: installationIdentity)
    }

    /// Only metadata is fetched here. Three concurrent requests keep large
    /// installed libraries from exhausting the public launcher endpoint.
    private func scheduleChecks(generation: UUID, identity: String?) {
        guard generation == updateGeneration, identity == installationIdentity else { return }
        // Resolve friendly titles in bounded catalog batches before starting
        // package checks. At most three API requests are active in this pass.
        if titleCheckActive { return }
        if !pendingTitleChecks.isEmpty {
            let ids = pendingTitleChecks.removeFirst()
            titleCheckActive = true
            titleRequest = service.list(ids: ids) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.updateGeneration == generation, self.installationIdentity == identity else { return }
                    self.titleRequest = nil
                    self.titleCheckActive = false
                    let selectedID = self.selectedAddon?.id
                    if case .success(let items) = result {
                        for item in items where self.lastInventory[item.id] != nil { self.knownAddons[item.id] = item }
                    }
                    self.reloadTable(selecting: selectedID)
                    self.scheduleChecks(generation: generation, identity: identity)
                }
            }
            renderUpdates(); renderSelection()
            return
        }
        while activeChecks.count < 3, !pendingChecks.isEmpty {
            let id = pendingChecks.removeFirst()
            activeChecks.insert(id)
            let task = service.package(id: id) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.updateGeneration == generation, self.installationIdentity == identity else { return }
                    self.activeChecks.remove(id)
                    self.updateRequests[id] = nil
                    guard self.lastInventory[id] != nil else { return }
                    switch result {
                    case .success(let package): self.packages[id] = package
                    case .failure(let error): self.packageErrors[id] = error.localizedDescription
                    }
                    self.scheduleChecks(generation: generation, identity: identity)
                }
            }
            if let task { updateRequests[id] = task }
        }
        checking = !pendingChecks.isEmpty || !activeChecks.isEmpty
        table.reloadData()
        renderUpdates()
        renderSelection()
    }

    @objc private func installSelectedAddon() {
        guard !modifying, let addon = selectedAddon, let inventory = installedInventory else { return }
        if inventory[addon.id] != nil {
            guard !checking else { return }
            guard let status = updateStatus(for: addon.id), let package = packages[addon.id] else {
                checkForUpdates()
                return
            }
            guard installationAvailable, status == .updateAvailable || status == .unknown, let updateAddon else { return }
            modifying = true
            cancelUpdateChecks()
            installNotice = .updating(addon.title)
            let generation = operationGeneration
            renderCatalog(); renderUpdates(); renderSelection()
            updateAddon(addon, package) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.operationGeneration == generation else { return }
                    self.modifying = false
                    switch result {
                    case .success(let modules): self.installNotice = modules.isEmpty ? nil : .updated(addon.title)
                    case .failure(let error): self.installNotice = error is CancellationError ? nil : .updateFailed(addon.title, error)
                    }
                    self.renderCatalog(); self.renderUpdates(); self.renderSelection()
                    self.startInitialUpdateCheckIfNeeded()
                }
            }
        } else {
            guard installationAvailable, !loading, let installAddon else { return }
            modifying = true
            cancelUpdateChecks()
            installNotice = .installing(addon.title)
            let generation = operationGeneration
            renderCatalog(); renderUpdates(); renderSelection()
            installAddon(addon) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.operationGeneration == generation else { return }
                    self.modifying = false
                    switch result {
                    case .success: self.installNotice = .installed(addon.title)
                    case .failure(let error): self.installNotice = .failed(addon.title, error)
                    }
                    self.renderCatalog(); self.renderUpdates(); self.renderSelection()
                    self.startInitialUpdateCheckIfNeeded()
                }
            }
        }
    }

    @objc private func updateAll() {
        guard installationAvailable, !checking, !modifying, let updateAllAddons else { return }
        let plan = availableUpdates
        guard !plan.isEmpty else { return }
        modifying = true
        cancelUpdateChecks()
        installNotice = .updatingAll
        let generation = operationGeneration
        renderCatalog(); renderUpdates(); renderSelection()
        updateAllAddons(plan) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.operationGeneration == generation else { return }
                self.modifying = false
                switch result {
                case .success(let count): self.installNotice = count == 0 ? nil : .updatedAll(count)
                case .failure(let error): self.installNotice = error is CancellationError ? nil : .updateAllFailed(error)
                }
                self.renderCatalog(); self.renderUpdates(); self.renderSelection()
                self.startInitialUpdateCheckIfNeeded()
            }
        }
    }

    @objc private func restoreSelectedAddon() {
        guard installationAvailable, installedInventory != nil, !modifying, let addon = selectedAddon,
              let backup = addonBackups[addon.id], let restoreAddon else { return }
        modifying = true
        cancelUpdateChecks()
        installNotice = .restoring(addon.title)
        let generation = operationGeneration
        renderCatalog(); renderUpdates(); renderSelection()
        restoreAddon(addon, backup) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.operationGeneration == generation else { return }
                self.modifying = false
                switch result {
                case .success(let modules): self.installNotice = modules.isEmpty ? nil : .restored(addon.title)
                case .failure(let error): self.installNotice = error is CancellationError ? nil : .restoreFailed(addon.title, error)
                }
                self.renderCatalog(); self.renderUpdates(); self.renderSelection()
                self.startInitialUpdateCheckIfNeeded()
            }
        }
    }

    @objc private func removeSelectedAddon() {
        guard installationAvailable, !modifying, let addon = selectedAddon,
              installedInventory?[addon.id] != nil, let removeAddon else { return }
        modifying = true
        cancelUpdateChecks()
        installNotice = nil
        let generation = operationGeneration
        renderCatalog(); renderUpdates(); renderSelection()
        removeAddon(addon) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.operationGeneration == generation else { return }
                self.modifying = false
                switch result {
                case .success(true): self.installNotice = .removed(addon.title)
                case .success(false): break
                case .failure(let error): self.installNotice = .removalFailed(addon.title, error)
                }
                self.renderCatalog(); self.renderUpdates(); self.renderSelection()
                self.startInitialUpdateCheckIfNeeded()
            }
        }
    }
}
