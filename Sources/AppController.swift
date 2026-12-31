import AppKit
import UniformTypeIdentifiers
import Network

private let amber = NSColor(calibratedRed: 1, green: 0.66, blue: 0.27, alpha: 1)
private let muted = NSColor(calibratedRed: 0.58, green: 0.63, blue: 0.71, alpha: 1)

final class Surface: NSView {
    init(_ color: NSColor, radius: CGFloat = 0) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
    }
    required init?(coder: NSCoder) { fatalError() }
}

private final class LauncherScrollDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private enum Pane: Int {
        case game
        case addons
        case news
        case help
    }

    private var window: NSWindow!
    private var selected: GameInstallation?
    private let core = LauncherCore()
    private var busy = false
    private var game: NSRunningApplication?
    private var gameProcess: Process?
    private var timer: Timer?
    private var connection: NWConnection?
    private let news = FirestormNewsView(frame: .zero)
    private let realmStatus = FirestormRealmView(frame: .zero)
    private let fixes = FirestormFixesView(frame: .zero)
    private let updates = LauncherUpdatesView()
    private let addons = FirestormAddonsView(frame: .zero)
    private let addonService = FirestormAddonService()
    private let addonInstaller = FirestormAddonInstaller()
    private let addonMonitor = AddonUpdateMonitor()
    private var addonInventoryScanning = false
    private var addonInventoryRetryIdentity: String?
    private var addonInventoryRetryAfter = Date.distantPast
    private var clientTransferActive = false
    private var exportingDiagnostics = false
    private struct PendingClientTransfer: Codable {
        let sourceRoot: String
        let sourceVolumeIdentifier: String?
        let requestedDestination: String
        var targetRecord: APFSGameVolume.Record?
    }
    private static let pendingTransferPreference = "PendingClientTransfer"
    private var pendingClientTransfer: PendingClientTransfer? {
        get {
            UserDefaults.standard.data(forKey: Self.pendingTransferPreference)
                .flatMap { try? JSONDecoder().decode(PendingClientTransfer.self, from: $0) }
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: Self.pendingTransferPreference)
            } else { UserDefaults.standard.removeObject(forKey: Self.pendingTransferPreference) }
        }
    }
    private var activePane: Pane = .game
    private var gamePane: NSScrollView?
    private var newsPane: NSScrollView?
    private var helpPane: NSScrollView?
    private let help = LauncherHelpView(frame: .zero)
    private var navigationButtons: [NSButton] = []
    private var pageTitle = NSTextField(labelWithString: "Midnight")
    private var clientOptions = NSButton()
    private var fullDataPanel: NSView?
    private var fullDataHeading: NSTextField?
    private var offeredUpdatesThisSession = Set<String>()
    private var updateSummary: String {
        L("Download about 402 MB to update your existing game. Your downloaded data, settings and add-ons will be kept. Allow 2 GB of free space.")
    }
    private var fullDataSummary = NSTextField(wrappingLabelWithString: "")
    private var dataStatus = NSTextField(labelWithString: "")
    private var guidanceState: LauncherGuidance.InstallationState?
    private var guidanceRoot: URL?
    private var guidanceLocale: String?
    private var guidanceRequest = UUID()
    private var offeredFullDataThisSession = Set<String>()
    private var pendingGuidanceOffer = false
    private var addonInventoryRequest = UUID()
    private var path = NSTextField(wrappingLabelWithString: L("Choose an existing game folder containing Data and _midnight_."))
    private var status = NSTextField(wrappingLabelWithString: L("Install the game or choose an existing client to begin."))
    private var network = NSTextField(labelWithString: L("●  Checking login endpoint…"))
    private var proxySwitch = NSSwitch()
    private var badge = NSTextField(labelWithString: L("NO GAME SELECTED"))
    private var detail = NSTextField(wrappingLabelWithString: "")
    private var language = NSPopUpButton()
    private var interfaceLanguage = NSPopUpButton()
    private let interfaceLanguageIDs = ["auto", "en", "ru"]
    private var launcherVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    private var progress = NSProgressIndicator()
    private var downloadBar = NSProgressIndicator()
    private var pause = NSButton(title: L("Pause"), target: nil, action: nil)
    private var installCancellation: InstallCancellation?
    private var pendingInstallDestination: URL?
    private var managedVolumeRecord: APFSGameVolume.Record?
    private let volumeDiagnostics = APFSVolumeDiagnostics()
    private var managedVolumeUnavailable = false
    private var managedVolumeInvalid = false
    private var preparingVolume = false
    private var managedVolumeActionReady = false
    private enum ManagedVolumeAction { case startup, install, verify, launch, fullDownload }
    private static let managedVolumePreference = "ManagedAPFSGameVolume"
    private static let managedPendingPreference = "ManagedAPFSInstallPending"
    private static let managedDestinationPreference = "ManagedAPFSGameDestination"
    private var launchNoticeVisible = false
    private var diagnostics = LauncherDiagnostics()
    private var loginDiagnosticsStatus: LauncherDiagnostics.LoginStatus = .checking
    private static var coldStartHint: String { L("First launch after a starter install may take around 10 minutes, or longer on slow connections. WoW may bounce in the Dock with no window while more data downloads. Please wait.") }
    private static var defaultHint: String { L("The starter download is about 297 MB. You can download the full game data before playing.") }
    private var play = NSButton(title: L("Play"), target: nil, action: nil)
    private var mutationButtons: [NSButton] = []
    private var fullDataButton: NSButton?
    private var pausedFullDataRoot: URL?
    private let localeIDs = ["ruRU", "enUS", "enGB", "deDE", "frFR", "esES"]
    private var messages = [String]()

    func applicationDidFinishLaunching(_ notification: Notification) {
        addonMonitor.changed = { [weak self] snapshot in
            guard let self else { return }
            if snapshot.identity == self.selected?.root.standardizedFileURL.path {
                self.addons.applyUpdateSnapshot(snapshot)
            }
            self.updateAddonIndicator()
        }
        addons.checkUpdates = { [weak self] in self?.refreshInstalledAddons(forceCheck: true) }
        addons.restoreAddon = { [weak self] addon, backup, completion in
            guard let self else { completion(.failure(CancellationError())); return }
            self.restoreAddon(addon, backup: backup, completion: completion)
        }
        addons.installAddon = { [weak self] addon, completion in
            guard let self else {
                completion(.failure(LauncherFailure(L("Choose a game client to manage add-ons."))))
                return
            }
            self.installAddon(addon, completion: completion)
        }
        addons.removeAddon = { [weak self] addon, completion in
            guard let self else { completion(.success(false)); return }
            self.removeAddon(addon, completion: completion)
        }
        addons.updateAddon = { [weak self] addon, package, completion in
            guard let self else {
                completion(.failure(LauncherFailure(L("Choose a game client to manage add-ons."))))
                return
            }
            self.updateAddon(addon, package: package, completion: completion)
        }
        addons.updateAllAddons = { [weak self] items, completion in
            guard let self else {
                completion(.failure(LauncherFailure(L("Choose a game client to manage add-ons."))))
                return
            }
            self.updateAllAddons(items, completion: completion)
        }
        updates.downloadUnavailableReason = { [weak self] in
            guard let self else { return "The launcher is not ready to update." }
            return self.busy ? "Wait for the current game operation to finish, then try again." : nil
        }
        updates.installationUnavailableReason = { [weak self] in
            guard let self else { return "The launcher is not ready to update." }
            if self.busy { return "Wait for the current game operation to finish, then try again." }
            if self.gameProcess?.isRunning == true || self.game?.isTerminated == false || LauncherCore.gameIsRunning() {
                return "Close World of Warcraft before installing the launcher update."
            }
            if self.window?.attachedSheet != nil {
                return "Close the open dialog before installing the launcher update."
            }
            return nil
        }
        updates.preparationChanged = { [weak self] in self?.updateButtons() }
        updates.showGamePane = { [weak self] in
            guard let self else { return }
            self.activePane = .game
            self.displayPane()
        }
        buildWindow()
        let savedManagedVolume = UserDefaults.standard.data(forKey: Self.managedVolumePreference)
        if let savedManagedVolume {
            managedVolumeRecord = try? JSONDecoder().decode(APFSGameVolume.Record.self, from: savedManagedVolume)
            managedVolumeUnavailable = true
            managedVolumeInvalid = managedVolumeRecord == nil
        } else {
            if let saved = UserDefaults.standard.string(forKey:"ClientRoot"), let found = try? GameInstallation.inspect(URL(fileURLWithPath:saved)) { selected = found }
            if selected == nil { selected = LauncherCore.candidates().compactMap { try? GameInstallation.inspect($0) }.first }
        }
        displayPath()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        if managedVolumeRecord != nil {
            mountManagedVolume(for: .startup)
        } else if savedManagedVolume != nil {
            log(L("The saved APFS game volume information is invalid. Choose an existing client or a new installation location."), error: true)
        } else {
            verify()
        }
        checkNetwork()
        updates.startAutomaticChecks()
        timer = Timer.scheduledTimer(withTimeInterval:3,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.observeGame() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool { true }
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if busy || exportingDiagnostics || (updates.isPreparing && !updates.replacementStarted) { NSSound.beep(); return .terminateCancel }
        return .terminateNow
    }
    func windowShouldClose(_ sender:NSWindow)->Bool { !busy && !updates.isPreparing && !exportingDiagnostics }

    private func label(_ text:String,size:CGFloat = 13,weight:NSFont.Weight = .regular,color:NSColor = .labelColor)->NSTextField {
        let v = NSTextField(labelWithString:text)
        v.font = .systemFont(ofSize:size,weight:weight)
        v.textColor = color
        return v
    }
    private func button(_ title:String,_ selector:Selector,primary:Bool = false)->NSButton {
        let b = NSButton(title:title,target:self,action:selector)
        b.bezelStyle = .rounded
        b.controlSize = .large
        if primary { b.bezelColor = amber; b.contentTintColor = .black; b.font = .systemFont(ofSize:16,weight:.bold) }
        mutationButtons.append(b)
        return b
    }
    private func column(_ views:[NSView],spacing:CGFloat = 12)->NSStackView {
        let stack = NSStackView(views:views)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        return stack
    }
    private func row(_ views:[NSView],spacing:CGFloat = 8)->NSStackView {
        let stack = NSStackView(views:views); stack.spacing = spacing; stack.alignment = .centerY
        return stack
    }
    private func pin(_ v:NSView,in parent:NSView,insets:CGFloat = 0) {
        parent.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo:parent.leadingAnchor,constant:insets),v.trailingAnchor.constraint(equalTo:parent.trailingAnchor,constant:-insets),v.topAnchor.constraint(equalTo:parent.topAnchor,constant:insets),v.bottomAnchor.constraint(equalTo:parent.bottomAnchor,constant:-insets)])
    }

    private func makeScrollPane(_ body: NSStackView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let document = LauncherScrollDocument()
        scroll.documentView = document
        document.addSubview(body)
        document.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            body.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            body.topAnchor.constraint(equalTo: document.topAnchor),
            body.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        return scroll
    }

    private func buildWindow() {
        if window == nil {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.minSize = NSSize(width: 920, height: 650)
        }
        mutationButtons.removeAll()
        navigationButtons.removeAll()
        [news, realmStatus, fixes, updates, addons, help].forEach { $0.removeFromSuperview() }
        path = NSTextField(wrappingLabelWithString: "")
        status = NSTextField(wrappingLabelWithString: L("Install the game or choose an existing client to begin."))
        network = NSTextField(labelWithString: L("●  Checking login endpoint…"))
        proxySwitch = NSSwitch()
        badge = NSTextField(labelWithString: L("NO GAME SELECTED"))
        detail = NSTextField(wrappingLabelWithString: "")
        language = NSPopUpButton()
        interfaceLanguage = NSPopUpButton()
        progress = NSProgressIndicator()
        downloadBar = NSProgressIndicator()
        pause = NSButton(title: L("Pause"), target: nil, action: nil)
        play = NSButton(title: L("Play"), target: nil, action: nil)
        dataStatus = NSTextField(labelWithString: "")
        fullDataSummary = NSTextField(wrappingLabelWithString: "")
        window.title = "Firestorm Launcher"
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(calibratedRed: 0.055, green: 0.067, blue: 0.09, alpha: 1)
        let content = NSView()
        window.contentView = content
        let sidebar = Surface(NSColor(calibratedRed: 0.075, green: 0.086, blue: 0.11, alpha: 1))
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(sidebar)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: content.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 190),
        ])
        let brand = label("Firestorm", size: 21, weight: .bold)
        let edition = label("macOS · \(launcherVersion)", size: 11, color: muted)
        let brandStack = column([brand, edition], spacing: 5)
        let navigationTitles = [L("Game"), L("Add-ons"), L("News"), L("Help")]
        let symbols = ["play.rectangle", "puzzlepiece.extension", "newspaper", "questionmark.circle"]
        for index in navigationTitles.indices {
            let navigation = NSButton(title: navigationTitles[index], target: self, action: #selector(changePane(_:)))
            navigation.tag = index
            navigation.image = NSImage(systemSymbolName: symbols[index], accessibilityDescription: nil)
            navigation.imagePosition = .imageLeading
            navigation.alignment = .left
            navigation.isBordered = false
            navigation.font = .systemFont(ofSize: 13, weight: .medium)
            navigation.wantsLayer = true
            navigation.layer?.cornerRadius = 8
            navigation.heightAnchor.constraint(equalToConstant: 36).isActive = true
            navigationButtons.append(navigation)
        }
        let navigation = column(navigationButtons, spacing: 5)
        let sideTop = column([brandStack, navigation], spacing: 24)
        sidebar.addSubview(sideTop)
        sideTop.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sideTop.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            sideTop.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -18),
            sideTop.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 22),
            navigation.widthAnchor.constraint(equalTo: sideTop.widthAnchor),
        ])
        navigationButtons.forEach { $0.widthAnchor.constraint(equalTo: navigation.widthAnchor).isActive = true }
        interfaceLanguage.addItems(withTitles: [L("Automatic"), "English", "Русский"])
        interfaceLanguage.menu?.autoenablesItems = false
        let savedInterfaceLanguage = UserDefaults.standard.string(forKey: "LauncherLanguage") ?? "auto"
        interfaceLanguage.selectItem(at: interfaceLanguageIDs.firstIndex(of: savedInterfaceLanguage) ?? 0)
        interfaceLanguage.target = self
        interfaceLanguage.action = #selector(interfaceLanguageChanged)
        interfaceLanguage.setAccessibilityLabel(L("Interface language"))
        let interfacePreferences = column([label(L("Interface language"), size: 10, color: muted), interfaceLanguage], spacing: 5)
        let aboutButton = NSButton(title: L("About launcher"), target: self, action: #selector(about))
        aboutButton.isBordered = false
        aboutButton.font = .systemFont(ofSize: 11)
        aboutButton.contentTintColor = muted
        let sideBottom = column([realmStatus, interfacePreferences, aboutButton], spacing: 14)
        sidebar.addSubview(sideBottom)
        sideBottom.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sideBottom.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            sideBottom.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -18),
            sideBottom.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -18),
            sideBottom.topAnchor.constraint(greaterThanOrEqualTo: sideTop.bottomAnchor, constant: 16),
            realmStatus.widthAnchor.constraint(equalTo: sideBottom.widthAnchor),
            interfaceLanguage.widthAnchor.constraint(equalTo: sideBottom.widthAnchor),
        ])

        pageTitle = label("Midnight", size: 26, weight: .bold)
        clientOptions = NSButton(title: L("Manage…"), target: self, action: #selector(showClientOptions(_:)))
        clientOptions.bezelStyle = .rounded
        clientOptions.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
        clientOptions.imagePosition = .imageLeading
        clientOptions.setAccessibilityLabel(L("Game and launcher options"))
        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = row([pageTitle, headerSpacer, clientOptions])
        network.font = .systemFont(ofSize: 11)
        network.textColor = muted
        let connectionSpacer = NSView()
        connectionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let proxyLabel = label(L("RU proxy"), size: 12, weight: .medium)
        let proxyHelp = L("Use the Russian proxy for game login, streaming and downloads. Turn it off to use the regular Firestorm servers.")
        proxyLabel.toolTip = proxyHelp
        proxySwitch.controlSize = .small
        proxySwitch.state = FirestormRouting.shared.proxyEnabled ? .on : .off
        proxySwitch.target = self
        proxySwitch.action = #selector(proxyChanged(_:))
        proxySwitch.setAccessibilityLabel(L("RU proxy"))
        proxySwitch.setAccessibilityHelp(proxyHelp)
        proxySwitch.toolTip = proxyHelp
        let connectionRow = row([network, connectionSpacer, proxyLabel, proxySwitch])
        badge.font = .systemFont(ofSize: 10, weight: .semibold)
        badge.textColor = amber
        path.font = .systemFont(ofSize: 11)
        path.textColor = muted
        path.isSelectable = true
        path.maximumNumberOfLines = 2
        path.lineBreakMode = .byTruncatingMiddle
        dataStatus.font = .systemFont(ofSize: 11)
        dataStatus.textColor = muted
        let choose = button(L("Locate game…"), #selector(choose))
        let location = button(L("Install location…"), #selector(chooseInstallLocation))
        language.addItems(withTitles: [L("Russian"), L("English (US)"), L("English (UK)"), L("German"), L("French"), L("Spanish")])
        language.menu?.autoenablesItems = false
        let savedLocale = UserDefaults.standard.string(forKey: "GameLocale") ?? "enUS"
        language.selectItem(at: localeIDs.firstIndex(of: savedLocale) ?? 0)
        language.target = self
        language.action = #selector(localeChanged)
        language.setAccessibilityLabel(L("Game language"))
        let clientCard = Surface(NSColor(calibratedRed: 0.09, green: 0.106, blue: 0.14, alpha: 1), radius: 12)
        let cardStack = column([
            row([label(L("Game client"), size: 14, weight: .semibold), badge], spacing: 16),
            path, dataStatus,
            row([label(L("Game language"), size: 11, color: muted), language], spacing: 12),
            row([choose, location]),
        ], spacing: 11)
        pin(cardStack, in: clientCard, insets: 18)
        let fullPanel = Surface(NSColor(calibratedRed: 0.09, green: 0.106, blue: 0.14, alpha: 1), radius: 12)
        fullDataPanel = fullPanel
        let fullData = NSButton(title: L("Download full game data"), target: self, action: #selector(downloadFullData))
        fullData.bezelStyle = .rounded
        fullData.controlSize = .regular
        fullDataButton = fullData
        fullDataSummary.font = .systemFont(ofSize: 11)
        fullDataSummary.textColor = muted
        fullDataSummary.maximumNumberOfLines = 3
        let heading = label(L("Download before playing"), size: 14, weight: .semibold)
        fullDataHeading = heading
        let fullStack = column([heading, fullDataSummary, fullData], spacing: 8)
        pin(fullStack, in: fullPanel, insets: 18)
        let signInTip = NSTextField(wrappingLabelWithString: L("Sign-in tip: type your password manually in World of Warcraft. Pasted passwords may be read incorrectly."))
        signInTip.font = .systemFont(ofSize: 11)
        signInTip.textColor = muted
        signInTip.maximumNumberOfLines = 3
        let main = column([updates, connectionRow, clientCard, fullPanel, signInTip], spacing: 16)
        main.detachesHiddenViews = true
        let gameScroll = makeScrollPane(main)
        let newsBody = column([news, fixes], spacing: 24)
        let newsScroll = makeScrollPane(newsBody)
        help.openLogs = { [weak self] in self?.openLogs() }
        help.copyDiagnostics = { [weak self] in self?.copyDiagnostics() }
        help.reportIssue = { [weak self] in self?.reportIssue() }
        help.refreshLocalization()
        let helpBody = column([help], spacing: 0)
        let helpScroll = makeScrollPane(helpBody)
        gamePane = gameScroll
        newsPane = newsScroll
        helpPane = helpScroll
        let pane = NSView()
        pin(gameScroll, in: pane)
        pin(addons, in: pane)
        pin(newsScroll, in: pane)
        pin(helpScroll, in: pane)
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.isSelectable = true
        status.maximumNumberOfLines = 2
        detail.font = .systemFont(ofSize: 10)
        detail.textColor = muted
        detail.maximumNumberOfLines = 2
        detail.stringValue = Self.defaultHint
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        downloadBar.style = .bar
        downloadBar.isIndeterminate = false
        downloadBar.minValue = 0
        downloadBar.maxValue = 1
        downloadBar.isHidden = true
        pause.target = self
        pause.action = #selector(pauseInstall)
        pause.bezelStyle = .rounded
        pause.isHidden = true
        play.target = self
        play.action = #selector(launch)
        play.bezelStyle = .rounded
        play.controlSize = .large
        play.bezelColor = amber
        play.contentTintColor = .black
        play.font = .systemFont(ofSize: 16, weight: .bold)
        let bottom = row([progress, play, pause], spacing: 12)
        let footer = column([status, detail, downloadBar, bottom], spacing: 7)
        [header, pane, footer].forEach { content.addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 26),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -26),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 25),
            pane.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            pane.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 22),
            pane.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -18),
            footer.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            updates.widthAnchor.constraint(equalTo: main.widthAnchor),
            connectionRow.widthAnchor.constraint(equalTo: main.widthAnchor),
            clientCard.widthAnchor.constraint(equalTo: main.widthAnchor),
            fullPanel.widthAnchor.constraint(equalTo: main.widthAnchor),
            fullDataSummary.widthAnchor.constraint(equalTo: fullStack.widthAnchor),
            signInTip.widthAnchor.constraint(equalTo: main.widthAnchor),
            path.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            news.widthAnchor.constraint(equalTo: newsBody.widthAnchor),
            fixes.widthAnchor.constraint(equalTo: newsBody.widthAnchor),
            help.widthAnchor.constraint(equalTo: helpBody.widthAnchor),
            status.widthAnchor.constraint(equalTo: footer.widthAnchor),
            detail.widthAnchor.constraint(equalTo: footer.widthAnchor),
            downloadBar.widthAnchor.constraint(equalTo: footer.widthAnchor),
            play.widthAnchor.constraint(equalToConstant: 180),
            play.heightAnchor.constraint(equalToConstant: 40),
        ])
        realmStatus.reload(language: LauncherLocalization.language)
        updates.refreshLocalization()
        addons.refreshLocalization()
        displayPane()
        updateAddonIndicator()
        displayPath()
        updateButtons()
    }

    @objc private func changePane(_ sender: NSButton) {
        guard let pane = Pane(rawValue: sender.tag) else { return }
        activePane = pane
        displayPane()
    }

    private func displayPane() {
        gamePane?.isHidden = activePane != .game
        addons.isHidden = activePane != .addons
        newsPane?.isHidden = activePane != .news
        helpPane?.isHidden = activePane != .help
        let titles = ["Midnight", L("Add-ons"), L("News"), L("Help")]
        pageTitle.stringValue = titles[activePane.rawValue]
        for navigation in navigationButtons {
            let active = navigation.tag == activePane.rawValue
            navigation.contentTintColor = active ? amber : .secondaryLabelColor
            navigation.layer?.backgroundColor = active ? NSColor(calibratedWhite: 1, alpha: 0.065).cgColor : NSColor.clear.cgColor
        }
        play.keyEquivalent = activePane == .game ? "\r" : ""
        if activePane == .addons { addons.loadIfNeeded() }
        if activePane == .news {
            news.reload(language: LauncherLocalization.language)
            fixes.reload(language: LauncherLocalization.language)
        }
        refreshInstalledAddons()
        if activePane == .game, pendingGuidanceOffer { offerFullDataIfNeeded() }
    }

    private func updateAddonIndicator() {
        guard navigationButtons.indices.contains(Pane.addons.rawValue) else { return }
        let snapshot = addonMonitor.snapshot
        let count = snapshot.identity == selected?.root.standardizedFileURL.path ? snapshot.updateCount : 0
        let navigation = navigationButtons[Pane.addons.rawValue]
        navigation.title = count > 0 ? LF("Add-ons · %d", count) : L("Add-ons")
        navigation.toolTip = count > 0 ? LF("%d add-on updates are available.", count) : L("Add-ons")
    }

    private func refreshInstalledAddons(forceCheck: Bool = false) {
        let request = UUID()
        addonInventoryRequest = request
        let identity = selected?.root.standardizedFileURL.path
        if identity != addonInventoryRetryIdentity {
            addonInventoryRetryIdentity = identity
            addonInventoryRetryAfter = .distantPast
        }
        updateAddonIndicator()
        addons.setInventoryError(nil)
        addons.setInstalledAddons(nil, identity: identity)
        guard let selected else {
            addonInventoryScanning = false
            addonMonitor.cancel()
            addons.setAddonBackups([:])
            updateAddonIndicator()
            return
        }
        addonInventoryScanning = true
        let resources = core.resources
        let mayRecover = !busy && !updates.isPreparing && !managedVolumeUnavailable && !LauncherCore.gameIsRunning()
        DispatchQueue.global(qos: .utility).async {
            let result = Result {
                if mayRecover {
                    return try LauncherCore(resources: resources).withAddonInstallation(selected) {
                        try FirestormAddonInstaller.recoverPendingUpdates(in: selected)
                        return (FirestormInstalledAddons.inventory(in: selected), try FirestormAddonBackups.latest(in: selected))
                    }
                }
                return (FirestormInstalledAddons.inventory(in: selected), try FirestormAddonBackups.latest(in: selected))
            }
            DispatchQueue.main.async {
                guard self.addonInventoryRequest == request else { return }
                self.addonInventoryScanning = false
                switch result {
                case .success(let (inventory, backups)):
                    self.addonInventoryRetryAfter = .distantPast
                    self.addons.setInstalledAddons(inventory, identity: identity)
                    self.addons.setAddonBackups(backups)
                    self.addons.applyUpdateSnapshot(self.addonMonitor.snapshot)
                    if let identity {
                        self.addonMonitor.check(inventory: inventory, identity: identity, force: forceCheck,
                                                allowed: !self.busy && !self.updates.isPreparing && !self.managedVolumeUnavailable)
                    }
                    self.updateAddonIndicator()
                case .failure(let error):
                    self.addonInventoryRetryAfter = Date().addingTimeInterval(60)
                    self.addonMonitor.cancel()
                    self.addons.setAddonBackups([:])
                    self.addons.setInventoryError(error.localizedDescription)
                    self.diagnostics.record(.updateAddon, error: error)
                    self.log(error.localizedDescription, error: true)
                }
            }
        }
    }

    @objc private func interfaceLanguageChanged() {
        guard !busy, !updates.isPreparing else { return }
        let index = interfaceLanguage.indexOfSelectedItem
        guard interfaceLanguageIDs.indices.contains(index) else { return }
        let badgeKey = InterfaceTranslations.russian.first { $0.value == badge.stringValue }?.key ?? badge.stringValue
        let networkKey = InterfaceTranslations.russian.first { $0.value == network.stringValue }?.key ?? network.stringValue
        let networkColor = network.textColor
        UserDefaults.standard.set(interfaceLanguageIDs[index], forKey: "LauncherLanguage")
        buildWindow()
        badge.stringValue = L(badgeKey)
        network.stringValue = L(networkKey)
        network.textColor = networkColor
        network.toolTip = FirestormRouting.shared.portal.host
        displayPath()
        if pendingInstallDestination != nil {
            detail.stringValue = L("Downloaded parts are saved. Keep the same game language and click Resume install or Install game to continue.")
        }
        Launcher.updateMenu()
        log(L("Interface language changed."))
    }

    private var locale:String { localeIDs[max(0,language.indexOfSelectedItem)] }
    @objc private func localeChanged() {
        UserDefaults.standard.set(locale, forKey: "GameLocale")
        log(LF("Game language selected: %@.", language.titleOfSelectedItem ?? locale))
        refreshGuidance()
    }
    private var installDestination:URL { UserDefaults.standard.string(forKey:"InstallDestination").map { URL(fileURLWithPath:$0,isDirectory:true) } ?? CleanInstaller.defaultDestination }
    private func displayPath() {
        if managedVolumeUnavailable, let record = managedVolumeRecord {
            path.stringValue = LF("APFS game image: %@", record.imageURL.path)
        } else if let pendingInstallDestination { path.stringValue = LF("Install location: %@", pendingInstallDestination.path) }
        else { path.stringValue = selected?.root.path ?? LF("Install location: %@", installDestination.path) }
        path.toolTip = path.stringValue
        if managedVolumeUnavailable, let record = managedVolumeRecord {
            if FileManager.default.fileExists(atPath: record.imageURL.path) {
                detail.stringValue = L("The drive and game image are available, but the APFS game volume could not be mounted. Click Play or Verify to retry, or open the APFS volume log for details. The image is kept.")
            } else if FileManager.default.fileExists(atPath: record.backingDirectory.path) {
                detail.stringValue = L("The drive is available, but the saved game image is missing. Restore the image or choose another client. No replacement image will be created automatically.")
            } else {
                detail.stringValue = L("Reconnect the external drive, then click Play or Verify to retry mounting the game image. Its saved installation is kept.")
            }
        } else if pendingInstallDestination == nil {
            detail.stringValue = selected.flatMap { coldStartNoticeIdentity(for:$0) } == nil ? Self.defaultHint : Self.coldStartHint
        }
    }
    private func log(_ text:String,error:Bool = false) { status.stringValue = text; status.textColor = error ? .systemRed : .labelColor; messages.append("\(Date().formatted(date:.omitted,time:.standard))  \(text)") }
    private func updateButtons() {
        let controlsEnabled = !busy && !updates.isPreparing
        for b in mutationButtons where b.isEnabled != controlsEnabled { b.isEnabled = controlsEnabled }
        let anyGameIsRunning = gameProcess?.isRunning == true || game?.isTerminated == false || LauncherCore.gameIsRunning()
        proxySwitch.isEnabled = controlsEnabled && !anyGameIsRunning
        if !busy, !anyGameIsRunning,
           status.stringValue == L("Close all running copies of World of Warcraft first.") {
            log(L("World of Warcraft is no longer running. You can try again."))
        }
        let managedFullResume = managedVolumeRecord != nil && pausedFullDataRoot != nil
        let fullDataRoot = selected?.root ?? (managedVolumeRecord != nil ? managedDestination : nil)
        let currentGuidance = guidanceRoot == selected?.root && guidanceLocale == locale ? guidanceState : nil
        let completed = currentGuidance?.fullDataInstalled == true
        let patch = currentGuidance?.updateAvailable == true
        let resume = currentGuidance?.fullDownloadPending == true || (fullDataRoot == pausedFullDataRoot && pausedFullDataRoot != nil)
        let canShowDownload = (selected != nil && currentGuidance?.isAvailable == true || managedFullResume) && (!completed || patch)
        fullDataHeading?.stringValue = patch ? L("Game update available · 68974e") : L("Download before playing")
        fullDataPanel?.isHidden = !canShowDownload
        let downloadEnabled = controlsEnabled && canShowDownload && !anyGameIsRunning
        if fullDataButton?.isEnabled != downloadEnabled { fullDataButton?.isEnabled = downloadEnabled }
        let downloadTitle = patch ? L("Install game update") : resume ? L("Resume full data download") : L("Download full game data")
        if fullDataButton?.title != downloadTitle { fullDataButton?.title = downloadTitle }
        fullDataSummary.stringValue = patch ? updateSummary : resume
            ? L("Downloaded parts are saved. Resume with the same game language; you can pause again at any time.")
            : L("Preload about 130 GB to reduce downloads while playing. Allow about 132 GB of additional free space. You can pause and resume.")
        dataStatus.isHidden = selected == nil || currentGuidance == nil
        dataStatus.stringValue = completed ? L("✓ Full game data installed") : L("Starter data · more assets download while playing")
        dataStatus.textColor = completed ? .systemGreen : muted
        fullDataButton?.toolTip = anyGameIsRunning ? L("Close all running copies of World of Warcraft first.") : patch ? updateSummary : L("Download about 130 GB from Firestorm for the selected language. Requires APFS and about 132 GB of additional free space. Small macOS-specific assets may still stream. Close World of Warcraft first. Downloads resume if interrupted.")
        language.isEnabled = controlsEnabled
        interfaceLanguage.isEnabled = controlsEnabled
        play.isEnabled = controlsEnabled
        if preparingVolume { play.title = L("Preparing volume…") }
        else if managedVolumeUnavailable, managedVolumeRecord != nil { play.title = L("Retry volume") }
        else if pendingInstallDestination != nil { play.title = installCancellation == nil ? L("Resume install") : L("Installing…") }
        else { play.title = selected == nil ? L("Install") : (gameProcess?.isRunning == true || game?.isTerminated == false ? L("Return to game") : L("Play")) }
        pause.isHidden = installCancellation == nil
        pause.isEnabled = !preparingVolume && (installCancellation.map { !$0.isCancelled } ?? false)
        pause.title = clientTransferActive
            ? (installCancellation?.isCancelled == true ? L("Cancelling…") : L("Cancel transfer"))
            : (preparingVolume ? L("Preparing volume…") : (installCancellation?.isCancelled == true ? L("Pausing…") : L("Pause")))
        if busy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        addons.setInstallationAvailable(controlsEnabled && selected != nil && !managedVolumeUnavailable && !anyGameIsRunning)
    }

    @objc private func showClientOptions(_ sender: NSButton) {
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        item(L("Locate game…"), #selector(choose))
        item(L("Install location…"), #selector(chooseInstallLocation))
        item(L("Show folder"), #selector(openFolder))
        menu.addItem(.separator())
        item(L("Verify"), #selector(verify))
        item(L("Repair client"), #selector(repair))
        item(L("Create separate copy…"), #selector(clone))
        item(L("Move client…"), #selector(moveClient))
        item(L("Restore backup"), #selector(restore))
        item(L("Reset cache"), #selector(clearCache))
        menu.addItem(.separator())
        item(L("Logs"), #selector(openLogs))
        item(L("Download log"), #selector(openDownloadLog))
        item(L("APFS volume log"), #selector(revealVolumeOperationLog))
        item(L("Copy diagnostics"), #selector(copyDiagnostics))
        item(L("Export diagnostics…"), #selector(exportDiagnostics))
        item(L("Storage details…"), #selector(showStorageDetails))
        item(L("Game download speed…"), #selector(showDownloadSettings))
        item(L("Report a problem ↗"), #selector(reportIssue))
        item(L("Help"), #selector(showHelp))
        item(L("Firestorm website ↗"), #selector(openSite))
        menu.addItem(.separator())
        item(L("Remove client…"), #selector(removeClient))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        if [#selector(openLogs), #selector(openDownloadLog), #selector(revealVolumeOperationLog),
            #selector(copyDiagnostics), #selector(reportIssue), #selector(showHelp), #selector(openSite),
            #selector(showStorageDetails), #selector(showDownloadSettings)].contains(action) { return window.attachedSheet == nil }
        if action == #selector(exportDiagnostics) { return !exportingDiagnostics && window.attachedSheet == nil }
        let managedActions = [#selector(choose), #selector(chooseInstallLocation), #selector(openFolder),
                              #selector(verify), #selector(repair), #selector(clone), #selector(restore),
                              #selector(clearCache), #selector(removeClient), #selector(moveClient)]
        // Pop-up choices and standard Edit/app menu commands do not describe
        // client mutations. Let their own controls handle availability.
        guard managedActions.contains(action) else { return true }
        guard !busy, !updates.isPreparing, window.attachedSheet == nil else { return false }
        if action == #selector(choose) || action == #selector(chooseInstallLocation) { return true }
        if action == #selector(removeClient) {
            return (selected != nil || managedVolumeRecord != nil) && gameProcess?.isRunning != true &&
                game?.isTerminated != false && !LauncherCore.gameIsRunning()
        }
        if action == #selector(verify) { return selected != nil || managedVolumeRecord != nil }
        if action == #selector(openFolder) { return selected != nil || pendingInstallDestination != nil }
        if action == #selector(moveClient), pendingInstallDestination != nil || managedVolumeUnavailable { return false }
        guard selected != nil else { return false }
        return gameProcess?.isRunning != true && game?.isTerminated != false && !LauncherCore.gameIsRunning()
    }

    @objc private func showHelp() {
        activePane = .help
        displayPane()
    }

    @objc private func reportIssue() {
        NSWorkspace.shared.open(URL(string: "https://github.com/kolyanok/firestorm-macos-launcher/issues/new")!)
    }

    @objc private func proxyChanged(_ sender: NSSwitch) {
        guard !busy, !updates.isPreparing, gameProcess?.isRunning != true,
              game?.isTerminated != false, !LauncherCore.gameIsRunning() else {
            sender.state = FirestormRouting.shared.proxyEnabled ? .on : .off
            updateButtons()
            return
        }
        FirestormRouting.shared.proxyEnabled = sender.state == .on
        checkNetwork()
    }

    @objc private func showDownloadSettings() {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("Game download speed")
        alert.informativeText = L("Applies immediately to starter and full downloads.")
        let limits = GameDownloadLimit.allCases
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
        popup.addItems(withTitles: limits.map(\.title))
        popup.menu?.autoenablesItems = false
        popup.selectItem(at: limits.firstIndex(of: GameDownloadPreferences.shared.limit) ?? 0)
        popup.target = self
        popup.action = #selector(downloadLimitChanged(_:))
        popup.setAccessibilityLabel(L("Game download speed"))
        alert.accessoryView = popup
        alert.addButton(withTitle: L("Done"))
        alert.beginSheetModal(for: window)
    }

    @objc private func downloadLimitChanged(_ sender: NSPopUpButton) {
        let limits = GameDownloadLimit.allCases
        guard limits.indices.contains(sender.indexOfSelectedItem) else { return }
        GameDownloadPreferences.shared.limit = limits[sender.indexOfSelectedItem]
    }

    @objc private func showStorageDetails() {
        guard window.attachedSheet == nil else { return }
        let details = LauncherStorageView(root: selected?.root, record: managedVolumeRecord)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: LauncherStorageView.preferredSize),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = L("Storage details")
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = details
        details.onClose = { [weak panel, weak window] in
            guard let panel else { return }
            window?.endSheet(panel)
        }
        window.beginSheet(panel)
    }

    private func downloadProgressDetail(_ item: InstallProgress) -> String {
        let size = ByteCountFormatter.string(fromByteCount: item.completedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file)
        var suffix = ""
        if item.isNetworkTransfer, item.bytesPerSecond.isFinite, item.bytesPerSecond >= 0, item.bytesPerSecond < 1e15 {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            formatter.allowsNonnumericFormatting = false
            suffix = " · " + formatter.string(fromByteCount: Int64(item.bytesPerSecond)) + L("/s")
        }
        if item.isNetworkTransfer, let seconds = item.estimatedRemainingSeconds, seconds.isFinite, seconds > 0, seconds < 31_536_000 {
            let formatter = DateComponentsFormatter()
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = Locale(identifier: LauncherLocalization.language)
            formatter.calendar = calendar
            formatter.unitsStyle = .abbreviated
            formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : (seconds >= 60 ? [.minute, .second] : [.second])
            formatter.maximumUnitCount = 2
            if let time = formatter.string(from: max(1, seconds.rounded(.up))) {
                suffix += " · " + LF("Download: about %@ remaining", time)
            }
        }
        return LF("%@ / %@%@ · Downloads resume if interrupted.", size, total, suffix)
    }

    @objc private func exportDiagnostics() {
        guard !exportingDiagnostics, window.attachedSheet == nil else { return }
        let panel = NSSavePanel()
        panel.title = L("Export launcher diagnostics")
        panel.nameFieldStringValue = "Firestorm-Diagnostics.zip"
        panel.allowedContentTypes = [.zip]
        panel.message = L("Save a diagnostic ZIP with a summary and filtered launcher events. Nothing is uploaded automatically.")
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let destination = panel.url else { return }
            self.exportingDiagnostics = true
            let summary = self.diagnosticsReport()
            let root = self.selected?.root
            let fullRoot = self.fullDownloadDiagnosticRoot
            DispatchQueue.global(qos: .utility).async {
                let result = Result {
                    try LauncherDiagnosticExport.write(summary: summary, gameRoot: root, to: destination,
                                                       overwrite: true, fullDownloadRoot: fullRoot)
                }
                DispatchQueue.main.async {
                    self.exportingDiagnostics = false
                    switch result {
                    case .success:
                        self.log(L("Diagnostic ZIP saved. You can attach it to a GitHub issue."))
                        NSWorkspace.shared.activateFileViewerSelecting([destination])
                    case .failure(let error):
                        self.diagnostics.record(.exportDiagnostics, error: error)
                        self.log(error.localizedDescription, error: true)
                    }
                }
            }
        }
    }

    private func pendingTransferMatches(_ pending: PendingClientTransfer, source: GameInstallation) -> Bool {
        if let identifier = pending.sourceVolumeIdentifier {
            return identifier == managedVolumeRecord?.identifier && managedDestination?.standardizedFileURL == source.root.standardizedFileURL
        }
        return pending.sourceRoot == source.root.standardizedFileURL.path
    }

    @objc private func moveClient() {
        let source: GameInstallation
        do {
            source = try clientForAddonChanges()
            guard pendingInstallDestination == nil, !managedVolumeUnavailable else {
                throw LauncherFailure(L("Finish the starter installation and connect the game volume before moving this client."))
            }
        } catch { log(error.localizedDescription, error: true); return }
        if let pending = pendingClientTransfer, pendingTransferMatches(pending, source: source) {
            let alert = NSAlert()
            alert.messageText = L("Resume client transfer?")
            alert.informativeText = LF("Saved destination: %@. The original client stays available until the copy is verified.", pending.requestedDestination)
            alert.addButton(withTitle: L("Resume transfer"))
            alert.addButton(withTitle: L("Choose another destination…")).keyEquivalent = ""
            alert.addButton(withTitle: L("Cancel")).keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { response in
                DispatchQueue.main.async {
                    if response == .alertFirstButtonReturn {
                        self.beginClientTransfer(source, to: URL(fileURLWithPath: pending.requestedDestination, isDirectory: true), targetRecord: pending.targetRecord)
                    } else if response == .alertSecondButtonReturn {
                        self.chooseTransferDestination(source)
                    }
                }
            }
        } else { chooseTransferDestination(source) }
    }

    private func chooseTransferDestination(_ source: GameInstallation) {
        guard !busy, !updates.isPreparing, window.attachedSheet == nil else { return }
        let panel = NSSavePanel()
        panel.title = L("Move game client")
        panel.nameFieldStringValue = source.root.lastPathComponent
        panel.canCreateDirectories = true
        panel.directoryURL = managedVolumeRecord?.backingDirectory ?? source.root.deletingLastPathComponent()
        panel.message = L("Choose a new folder on the destination drive. Settings, add-ons and paused downloads are copied and verified before switching. Previous partial transfers are kept if you choose another destination.")
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let destination = panel.url else { return }
            let saved = self.pendingClientTransfer
            let targetRecord = saved.flatMap {
                self.pendingTransferMatches($0, source: source) && $0.requestedDestination == destination.standardizedFileURL.path ? $0.targetRecord : nil
            }
            self.beginClientTransfer(source, to: destination, targetRecord: targetRecord)
        }
    }

    private func beginClientTransfer(_ source: GameInstallation, to destination: URL,
                                     targetRecord: APFSGameVolume.Record?) {
        guard selected?.root == source.root, !busy, !updates.isPreparing else { return }
        let sourceRecord = managedDestination?.standardizedFileURL == source.root.standardizedFileURL ? managedVolumeRecord : nil
        let destination = destination.standardizedFileURL
        pendingClientTransfer = PendingClientTransfer(sourceRoot: source.root.standardizedFileURL.path,
                                                      sourceVolumeIdentifier: sourceRecord?.identifier,
                                                      requestedDestination: destination.path, targetRecord: targetRecord)
        let token = InstallCancellation()
        installCancellation = token
        clientTransferActive = true
        busy = true
        downloadBar.isHidden = false
        downloadBar.doubleValue = 0
        badge.stringValue = L("MOVING CLIENT")
        addonMonitor.cancel()
        updateButtons()
        log(L("Copying and verifying the complete client. The original will be kept until verification finishes."))
        let resources = core.resources
        let recorder = volumeDiagnostics
        let pausedSource = pausedFullDataRoot == source.root
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try LauncherClientTransfer(core: LauncherCore(resources: resources), volume: Self.volumeHelper(recorder: recorder))
                    .transfer(source, to: destination, sourceRecord: sourceRecord, targetRecord: targetRecord,
                              cancellation: token, progress: { item in
                        DispatchQueue.main.async {
                            guard self.installCancellation === token, self.clientTransferActive else { return }
                            self.status.stringValue = item.message
                            self.downloadBar.doubleValue = item.fraction
                            self.detail.stringValue = LF("%@ / %@", ByteCountFormatter.string(fromByteCount: item.completedBytes, countStyle: .file),
                                                         ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file))
                        }
                    }, recordCreated: { record in
                        DispatchQueue.main.sync {
                            guard var pending = self.pendingClientTransfer,
                                  pending.requestedDestination == destination.path else { return }
                            pending.targetRecord = record
                            self.pendingClientTransfer = pending
                        }
                    })
            }
            DispatchQueue.main.async {
                self.busy = false
                self.clientTransferActive = false
                self.installCancellation = nil
                self.downloadBar.isHidden = true
                switch result {
                case .success(let moved):
                    if let record = moved.record {
                        self.persistManagedVolume(record, destination: moved.installation.root, installationPending: false)
                        self.managedVolumeUnavailable = false
                    } else { self.clearManagedVolumeSelection() }
                    self.pausedFullDataRoot = pausedSource ? moved.installation.root : nil
                    self.saveSelection(moved.installation)
                    self.pendingClientTransfer = nil
                    self.badge.stringValue = self.idleGameBadge
                    self.log(L("Client transferred and verified. The new location is selected."))
                    self.updateButtons()
                    self.offerOriginalTransferCleanup(moved)
                case .failure(let error):
                    if !token.isCancelled { self.diagnostics.record(.transferClient, error: error) }
                    self.badge.stringValue = self.idleGameBadge
                    self.log(error.localizedDescription, error: !token.isCancelled)
                    self.detail.stringValue = L("The original client is still selected. Use Move client again to resume the saved destination.")
                    self.updateButtons()
                    self.refreshInstalledAddons()
                }
            }
        }
    }

    private func offerOriginalTransferCleanup(_ moved: LauncherClientTransfer.Result) {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("The new client is ready")
        if !moved.canTrashSource {
            alert.informativeText = LF("The original APFS image was kept because it can contain files outside the copied client. You can inspect and remove it in Finder after checking the new installation.\n\n%@", moved.sourceRecord?.imageURL.path ?? moved.source.root.path)
            alert.addButton(withTitle: L("Done"))
            alert.addButton(withTitle: L("Show original")).keyEquivalent = ""
            alert.beginSheetModal(for: window) { response in
                if response == .alertSecondButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting([moved.sourceRecord?.imageURL ?? moved.source.root])
                }
            }
            return
        }
        alert.informativeText = LF("The verified client is selected at %@. Keep the original folder as a backup, or move it to the Trash. If the original changed since copying, it will be kept. Empty the Trash to reclaim space.\n\nOriginal: %@", moved.installation.root.path, moved.source.root.path)
        alert.addButton(withTitle: L("Keep original"))
        alert.addButton(withTitle: L("Move original to Trash")).keyEquivalent = ""
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            self.work(.transferClient, { _ in
                let cleanup = LauncherCore()
                let target = try cleanup.removalTarget(for: moved.source)
                try cleanup.trashClient(moved.source, confirmed: target) { folder in
                    let destinationLock = try cleanup.acquireLock(moved.installation.root)
                    defer { LauncherCore.releaseLock(destinationLock) }
                    try LauncherClientTransfer(core: cleanup).validateForSourceRemoval(moved)
                    try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
                }
                return L("Original client moved to the Trash. The transferred client remains selected.")
            })
        }
    }

    private func clearGuidance() {
        guidanceRequest = UUID()
        guidanceState = nil
        guidanceRoot = nil
        guidanceLocale = nil
        pendingGuidanceOffer = false
    }

    /// This reads only small metadata off the UI thread. Never scan world-data
    /// archives from the three-second game-process observer.
    private func refreshGuidance(offerWhenReady: Bool = false, then: (() -> Void)? = nil) {
        guard let selected, !managedVolumeUnavailable, pendingInstallDestination == nil else {
            clearGuidance()
            updateButtons()
            return
        }
        let root = selected.root
        let requestedLocale = locale
        let generation = UUID()
        guidanceRequest = generation
        if guidanceRoot != root || guidanceLocale != requestedLocale { guidanceState = nil }
        if offerWhenReady { pendingGuidanceOffer = true }
        updateButtons()
        DispatchQueue.global(qos: .utility).async {
            let inspected = LauncherGuidance.inspect(root: root, locale: requestedLocale)
            DispatchQueue.main.async {
                guard self.guidanceRequest == generation, self.selected?.root == root,
                      self.locale == requestedLocale, !self.managedVolumeUnavailable else { return }
                self.guidanceState = inspected
                self.guidanceRoot = root
                self.guidanceLocale = requestedLocale
                self.updateButtons()
                if !self.busy, inspected.fullDataInstalled {
                    self.detail.stringValue = L("The full game data for the selected language is installed. Future server updates may require more downloads.")
                }
                if let then { then() }
                else if self.pendingGuidanceOffer { self.offerFullDataIfNeeded() }
            }
        }
    }

    @discardableResult
    private func offerFullDataIfNeeded(launchAfterDeclining: Bool = false) -> Bool {
        guard launchAfterDeclining || (activePane == .game && !updates.isShowingManualCheck),
              let selected, guidanceRoot == selected.root, guidanceLocale == locale,
              let state = guidanceState else { return false }
        let context = LauncherGuidance.OfferContext(
            busy: busy || updates.isPreparing || preparingVolume || launchNoticeVisible,
            gameIsRunning: gameProcess?.isRunning == true || game?.isTerminated == false || LauncherCore.gameIsRunning(),
            installationPending: pendingInstallDestination != nil,
            volumeAvailable: !managedVolumeUnavailable,
            hasAttachedSheet: window.attachedSheet != nil,
            windowIsVisible: window.isVisible
        )
        let suppressed = Set(UserDefaults.standard.stringArray(forKey: "SuppressedFullDataOffers") ?? [])
        let patch = state.updateAvailable
        let shouldOffer = patch
            ? LauncherGuidance.shouldOfferUpdate(state, context: context, offeredThisSession: offeredUpdatesThisSession)
            : LauncherGuidance.shouldOfferFullData(state, context: context, suppressed: suppressed,
                                                     offeredThisSession: offeredFullDataThisSession)
        guard shouldOffer else {
            let done = patch ? offeredUpdatesThisSession.contains(state.identity)
                : state.fullDataInstalled || state.fullDownloadPending || suppressed.contains(state.identity) || offeredFullDataThisSession.contains(state.identity)
            if done {
                pendingGuidanceOffer = false
            }
            return false
        }
        pendingGuidanceOffer = false
        launchNoticeVisible = true
        let expectedLocale = locale
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = patch ? L("Game update available · 68974e") : L("Download game data before playing?")
        alert.informativeText = patch ? updateSummary : L("The starter client downloads world assets while you play, which can cause pauses on a slow connection. Preloading about 130 GB helps reduce this. Allow about 132 GB of additional free space. You can pause and resume the download. Some small assets may still stream.\n\nYou can also play now. The first launch may take several minutes before a window appears.")
        alert.addButton(withTitle: patch ? L("Install game update") : L("Download data"))
        alert.addButton(withTitle: launchAfterDeclining ? (patch ? L("Play") : L("Play with streaming")) : L("Later"))
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        if launchAfterDeclining { alert.addButton(withTitle: L("Cancel")) }
        alert.showsSuppressionButton = !patch
        if !patch { alert.suppressionButton?.title = L("Don't ask again for this installation") }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.launchNoticeVisible = false
            guard self.selected?.root == selected.root, self.locale == expectedLocale else { return }
            guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
            if patch { self.offeredUpdatesThisSession.insert(state.identity) }
            else { self.offeredFullDataThisSession.insert(state.identity) }
            if !patch, alert.suppressionButton?.state == .on {
                var saved = UserDefaults.standard.stringArray(forKey: "SuppressedFullDataOffers") ?? []
                if !saved.contains(state.identity) { saved.append(state.identity) }
                UserDefaults.standard.set(Array(saved.suffix(100)), forKey: "SuppressedFullDataOffers")
            }
            DispatchQueue.main.async {
                guard self.selected?.root == selected.root, self.locale == expectedLocale,
                      !self.busy, !self.updates.isPreparing, self.window.attachedSheet == nil else { return }
                if response == .alertFirstButtonReturn {
                    guard self.guidanceState?.identity == state.identity, self.guidanceState?.updateAvailable == patch else { return }
                    self.downloadFullData()
                }
                else if launchAfterDeclining { self.prepareAndLaunch(selected) }
            }
        }
        return true
    }

    private func clientForAddonChanges() throws -> GameInstallation {
        guard let selected else {
            throw LauncherFailure(L("Choose a game client to manage add-ons."))
        }
        guard !busy, !updates.isPreparing, window.attachedSheet == nil else {
            throw LauncherFailure(L("Wait for the current game operation to finish, then try again."))
        }
        guard gameProcess?.isRunning != true, game?.isTerminated != false, !LauncherCore.gameIsRunning() else {
            throw LauncherFailure(L("Close all running copies of World of Warcraft first."))
        }
        return selected
    }

    private func installAddon(_ addon: FirestormAddon, completion: @escaping (Result<[String], Error>) -> Void) {
        let selected: GameInstallation
        do { selected = try clientForAddonChanges() }
        catch {
            completion(.failure(error))
            return
        }
        busy = true
        updateButtons()
        log(LF("Installing add-on %@…", addon.title))
        let finish: (Result<[String], Error>) -> Void = { result in
            self.busy = false
            switch result {
            case .success: self.log(LF("Installed add-on %@.", addon.title))
            case .failure(let error):
                self.diagnostics.record(.installAddon, error: error)
                self.log(error.localizedDescription, error: true)
            }
            self.refreshInstalledAddons()
            self.updateButtons()
            completion(result)
        }
        addonService.package(id: addon.id) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let package): self.addonInstaller.install(package, in: selected, completion: finish)
                case .failure(let error): finish(.failure(error))
                }
            }
        }
    }

    private func restoreAddon(_ addon: FirestormAddon, backup: FirestormAddonBackups.Backup,
                              completion: @escaping (Result<[String], Error>) -> Void) {
        let installation: GameInstallation
        do {
            installation = try clientForAddonChanges()
            guard backup.addonID == addon.id else { throw FirestormAddonService.Failure.invalidResponse }
        } catch { completion(.failure(error)); return }
        busy = true
        updateButtons()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = LF("Restore the previous version of %@?", addon.title)
        alert.informativeText = LF("Saved version: %@. Current add-on files will be backed up before restoration. Your settings in WTF will be kept.", backup.version ?? L("Unknown"))
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Restore add-on")).keyEquivalent = ""
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else {
                self.busy = false
                self.updateButtons()
                completion(.failure(CancellationError()))
                return
            }
            self.log(LF("Restoring add-on %@…", addon.title))
            let resources = self.core.resources
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result {
                    try FirestormAddonBackups.restore(backup, in: installation, core: LauncherCore(resources: resources))
                }
                DispatchQueue.main.async {
                    self.busy = false
                    switch result {
                    case .success: self.log(LF("Restored add-on %@.", addon.title))
                    case .failure(let error):
                        self.diagnostics.record(.restoreAddon, error: error)
                        self.log(error.localizedDescription, error: true)
                    }
                    self.refreshInstalledAddons(forceCheck: true)
                    self.updateButtons()
                    completion(result)
                }
            }
        }
    }

    private func freshAddonStatus(_ package: FirestormAddonPackage, in installation: GameInstallation,
                                  completion: @escaping (Result<FirestormAddonUpdates.Status, Error>) -> Void) {
        let resources = core.resources
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try LauncherCore(resources: resources).withAddonInstallation(installation) {
                    try FirestormAddonInstaller.recoverPendingUpdates(in: installation)
                    guard let installed = FirestormInstalledAddons.inventory(in: installation)[package.id] else {
                        throw LauncherFailure(L("This add-on is no longer installed."))
                    }
                    return FirestormAddonUpdates.status(installed: installed, package: package)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func updateAddon(_ addon: FirestormAddon, package: FirestormAddonPackage,
                             completion: @escaping (Result<[String], Error>) -> Void) {
        let installation: GameInstallation
        do {
            installation = try clientForAddonChanges()
            guard package.id == addon.id else { throw FirestormAddonService.Failure.invalidResponse }
        } catch { completion(.failure(error)); return }
        busy = true
        updateButtons()
        let finish: (Result<[String], Error>) -> Void = { result in
            self.busy = false
            switch result {
            case .success: self.log(LF("Updated add-on %@.", addon.title))
            case .failure(let error) where error is CancellationError: break
            case .failure(let error):
                self.diagnostics.record(.updateAddon, error: error)
                self.log(error.localizedDescription, error: true)
            }
            self.refreshInstalledAddons()
            self.updateButtons()
            completion(result)
        }
        let perform = {
            guard self.selected?.root == installation.root else {
                finish(.failure(LauncherFailure(L("The game folder changed. Review it and try again."))))
                return
            }
            self.log(LF("Updating add-on %@…", addon.title))
            self.addonInstaller.update(package, in: installation, completion: finish)
        }
        freshAddonStatus(package, in: installation) { result in
            switch result {
            case .failure(let error): finish(.failure(error))
            case .success(.newerInstalled):
                finish(.failure(LauncherFailure(L("A newer add-on version is installed. It was kept."))))
            case .success(.current): finish(.failure(CancellationError()))
            case .success(.updateAvailable): perform()
            case .success(.unknown):
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = LF("Install the catalog version of %@?", addon.title)
                alert.informativeText = LF("The installed version cannot be compared reliably. This installs version %@ from Firestorm and may replace a newer or modified copy. Old add-on files will be backed up in Interface/.firestorm-addon-backups; settings in WTF will be kept.", package.version)
                alert.addButton(withTitle: L("Cancel"))
                alert.addButton(withTitle: L("Install catalog version")).keyEquivalent = ""
                alert.beginSheetModal(for: self.window) { response in
                    guard response == .alertSecondButtonReturn else {
                        finish(.failure(CancellationError())); return
                    }
                    DispatchQueue.main.async { perform() }
                }
            }
        }
    }

    private func updateAllAddons(_ items: [(FirestormAddon, FirestormAddonPackage)],
                                completion: @escaping (Result<Int, Error>) -> Void) {
        let installation: GameInstallation
        do {
            installation = try clientForAddonChanges()
            guard Set(items.map { $0.0.id }).count == items.count,
                  items.allSatisfy({ $0.0.id == $0.1.id }) else {
                throw FirestormAddonService.Failure.invalidResponse
            }
        } catch { completion(.failure(error)); return }
        guard !items.isEmpty else { completion(.success(0)); return }
        busy = true
        updateButtons()
        var updated = 0
        var failed = 0
        func finish() {
            busy = false
            let result: Result<Int, Error>
            if failed == 0 {
                log(LF("Updated %d add-ons.", updated))
                result = .success(updated)
            } else {
                let error = LauncherFailure(LF("Updated %d add-ons; %d failed. Open Logs for details.", updated, failed))
                log(error.localizedDescription, error: true)
                result = .failure(error)
            }
            refreshInstalledAddons()
            updateButtons()
            completion(result)
        }
        func next(_ index: Int) {
            guard index < items.count else { finish(); return }
            let (addon, package) = items[index]
            func recordFailure(_ error: Error) {
                failed += 1
                diagnostics.record(.updateAddon, error: error)
                log(LF("Could not update %@. %@", addon.title, error.localizedDescription), error: true)
            }
            freshAddonStatus(package, in: installation) { result in
                switch result {
                case .failure(let error): recordFailure(error); next(index + 1)
                case .success(.current), .success(.newerInstalled): next(index + 1)
                case .success(.unknown):
                    recordFailure(LauncherFailure(L("The installed add-on version could not be compared. Use Install catalog version for this add-on.")))
                    next(index + 1)
                case .success(.updateAvailable):
                    self.log(LF("Updating add-on %@…", addon.title))
                    self.addonInstaller.update(package, in: installation) { outcome in
                        switch outcome {
                        case .success: updated += 1; self.log(LF("Updated add-on %@.", addon.title))
                        case .failure(let error): recordFailure(error)
                        }
                        DispatchQueue.main.async { next(index + 1) }
                    }
                }
            }
        }
        next(0)
    }

    private func removeAddon(_ addon: FirestormAddon, completion: @escaping (Result<Bool, Error>) -> Void) {
        let selected: GameInstallation
        do { selected = try clientForAddonChanges() }
        catch {
            completion(.failure(error))
            return
        }
        busy = true
        updateButtons()
        func finish(_ result: Result<Bool, Error>) {
            busy = false
            switch result {
            case .success(true): log(LF("Moved %@ to the Trash.", addon.title))
            case .success(false): break
            case .failure(let error):
                diagnostics.record(.removeAddon, error: error)
                log(error.localizedDescription, error: true)
            }
            refreshInstalledAddons()
            updateButtons()
            completion(result)
        }

        let removalResources = core.resources
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result {
                try LauncherCore(resources: removalResources).withAddonInstallation(selected) {
                    try FirestormAddonInstaller.recoverPendingUpdates(in: selected)
                    return try FirestormAddonRemoval.target(id: addon.id, in: selected)
                }
            }
            DispatchQueue.main.async {
                switch outcome {
                case .failure(let error): finish(.failure(error))
                case .success(let target):
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = LF("Remove %@?", addon.title)
                    alert.informativeText = LF("These add-on folders will be moved to the Trash. Your settings in WTF will be kept.\n\n%@",
                                               target.folders.map(\.lastPathComponent).joined(separator: "\n"))
                    alert.addButton(withTitle: L("Cancel"))
                    alert.addButton(withTitle: L("Move to Trash")).keyEquivalent = ""
                    alert.beginSheetModal(for: self.window) { response in
                        guard response == .alertSecondButtonReturn else { finish(.success(false)); return }
                        let removalResources = self.core.resources
                        DispatchQueue.global(qos: .userInitiated).async {
                            let result = Result {
                                try FirestormAddonRemoval.trash(target, in: selected, core: LauncherCore(resources: removalResources))
                                return true
                            }
                            DispatchQueue.main.async { finish(result) }
                        }
                    }
                }
            }
        }
    }

    /// Keep the external image ownership record independently of its current
    /// mount path. No image is detached or deleted when a selection changes.
    private func persistManagedVolume(_ record: APFSGameVolume.Record, destination: URL? = nil, installationPending: Bool) {
        managedVolumeRecord = record
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: Self.managedVolumePreference)
        }
        UserDefaults.standard.set(installationPending, forKey: Self.managedPendingPreference)
        if let destination {
            UserDefaults.standard.set(destination.path, forKey: Self.managedDestinationPreference)
            UserDefaults.standard.set(destination.path, forKey: "ClientRoot")
        }
    }

    private func clearManagedVolumeSelection() {
        managedVolumeRecord = nil
        managedVolumeUnavailable = false
        managedVolumeInvalid = false
        for key in [Self.managedVolumePreference, Self.managedPendingPreference, Self.managedDestinationPreference] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private var managedDestination: URL? {
        UserDefaults.standard.string(forKey: Self.managedDestinationPreference).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private var fullDownloadDiagnosticRoot: URL? {
        if let selected { return selected.root }
        if let pausedFullDataRoot { return pausedFullDataRoot }
        guard let record = managedVolumeRecord else { return nil }
        if let managedDestination { return managedDestination }
        return record.mountPath.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(record.relativeGameFolder, isDirectory: true) }
    }

    private var idleGameBadge: String {
        if managedVolumeUnavailable, managedVolumeRecord != nil { return L("GAME VOLUME UNAVAILABLE") }
        if pausedFullDataRoot != nil { return L("FULL DATA DOWNLOAD PAUSED") }
        return L("READY TO PLAY")
    }

    private nonisolated static func volumeHelper(recorder: APFSVolumeDiagnostics) -> APFSGameVolume {
        return APFSGameVolume(runner: { arguments in
            try recorder.run(arguments, using: APFSGameVolume.runHdiutil)
        })
    }

    /// Observe the saved mount without issuing disk-management commands or
    /// creating anything at a stale /Volumes path. Run filesystem probes off
    /// the main thread, including after a data-download error.
    private nonisolated static func managedMountIsAvailable(_ record: APFSGameVolume.Record) -> Bool {
        guard let path = record.mountPath, let uuid = record.volumeUUID,
              let volume = try? APFSGameVolume.volumeInfo(at: URL(fileURLWithPath: path, isDirectory: true)) else { return false }
        return volume.fileSystem.lowercased() == "apfs" && volume.uuid == uuid && !volume.isReadOnly
    }

    private func markManagedVolumeUnavailable() {
        managedVolumeUnavailable = true
        selected = nil
        clearGuidance()
        badge.stringValue = L("GAME VOLUME UNAVAILABLE")
        refreshInstalledAddons()
        displayPath()
        updateButtons()
    }

    private func mountManagedVolume(for action: ManagedVolumeAction) {
        guard !busy, !updates.isPreparing, let record = managedVolumeRecord else { return }
        let token = InstallCancellation()
        installCancellation = token
        preparingVolume = true
        busy = true
        downloadBar.isHidden = true
        badge.stringValue = L("PREPARING GAME VOLUME")
        log(L("Mounting the APFS game image…"))
        updateButtons()
        let recorder = volumeDiagnostics
        DispatchQueue.global(qos: .userInitiated).async {
            let helper = Self.volumeHelper(recorder: recorder)
            let result = Result {
                try recorder.operation("remount") {
                    try helper.remount(record, cancellation: token) { message in
                        DispatchQueue.main.async { self.status.stringValue = message }
                    }
                }
            }
            DispatchQueue.main.async {
                self.preparingVolume = false
                self.busy = false
                self.installCancellation = nil
                switch result {
                case .success(let prepared):
                    let wasPending = UserDefaults.standard.bool(forKey: Self.managedPendingPreference)
                    self.persistManagedVolume(prepared.record ?? record, destination: prepared.destination, installationPending: wasPending)
                    self.managedVolumeUnavailable = false
                    if let found = try? GameInstallation.inspect(prepared.destination) {
                        self.saveSelection(found)
                        self.badge.stringValue = L("READY TO PLAY")
                    } else if wasPending {
                        self.selected = nil
                        self.pendingInstallDestination = prepared.destination
                        self.displayPath()
                        self.badge.stringValue = L("INSTALL PAUSED")
                        self.log(L("The APFS game image is ready. Click Resume install to continue."))
                    } else {
                        self.selected = nil
                        self.pendingInstallDestination = nil
                        self.badge.stringValue = L("SETUP REQUIRED")
                        self.displayPath()
                        self.log(L("The APFS game image is mounted, but its game client could not be found. Choose an existing client or a new installation location."), error: true)
                        self.updateButtons()
                        return
                    }
                    self.updateButtons()
                    self.managedVolumeActionReady = true
                    defer { self.managedVolumeActionReady = false }
                    switch action {
                    case .startup: if self.selected != nil { self.verify() }
                    case .install:
                        if self.selected != nil { self.verify() }
                        else { self.installGame() }
                    case .verify:
                        if self.selected != nil { self.verify() }
                        else { self.log(L("The APFS game image is ready. Click Resume install to continue.")) }
                    case .launch: self.launch()
                    case .fullDownload: self.downloadFullData()
                    }
                case .failure(let error):
                    self.managedVolumeUnavailable = true
                    self.selected = nil
                    self.badge.stringValue = L("GAME VOLUME UNAVAILABLE")
                    self.diagnostics.record(.mountVolume, error: error)
                    self.displayPath()
                    self.log(error.localizedDescription, error: true)
                    self.updateButtons()
                }
            }
        }
    }

    private func saveSelection(_ game: GameInstallation) {
        if managedVolumeInvalid { clearManagedVolumeSelection() }
        if managedVolumeRecord != nil {
            if managedDestination?.standardizedFileURL == game.root.standardizedFileURL {
                UserDefaults.standard.set(false, forKey: Self.managedPendingPreference)
                managedVolumeUnavailable = false
            } else {
                clearManagedVolumeSelection()
            }
        }
        pendingInstallDestination = nil
        if selected?.root != game.root { addons.clearOperationNotice() }
        selected = game
        UserDefaults.standard.set(game.root.path, forKey: "ClientRoot")
        displayPath()
        refreshInstalledAddons()
        refreshGuidance()
    }
    @objc private func chooseInstallLocation() {
        guard !busy, !updates.isPreparing else { return }
        let panel = NSSavePanel(); panel.title = L("Install Firestorm Midnight"); panel.nameFieldStringValue = "Firestorm Midnight"; panel.canCreateDirectories = true
        panel.directoryURL = installDestination.deletingLastPathComponent()
        panel.message = L("Choose a new folder. The macOS client is included. On drives that need it, the launcher creates an APFS game image automatically.")
        panel.beginSheetModal(for:window) { response in
            guard response == .OK, let url = panel.url else { return }
            self.clearManagedVolumeSelection()
            self.selected = nil
            UserDefaults.standard.removeObject(forKey: "ClientRoot")
            UserDefaults.standard.set(url.path,forKey:"InstallDestination")
            self.pendingInstallDestination = nil
            self.displayPath(); self.updateButtons(); self.log(LF("Install location: %@. Click Install game to begin.", url.path))
        }
    }
    @objc private func installGame() {
        guard !busy, !updates.isPreparing else { return }
        guard !managedVolumeInvalid else {
            log(L("The saved APFS game volume information is invalid. Choose an existing client or a new installation location."), error: true)
            return
        }
        if managedVolumeRecord != nil, !managedVolumeActionReady {
            mountManagedVolume(for: .install)
            return
        }
        let target = pendingInstallDestination ?? installDestination
        if FileManager.default.fileExists(atPath:target.path) {
            if let existing = try? GameInstallation.inspect(target) { saveSelection(existing); verify() }
            else { log(L("The install location already exists. Choose a new folder with Install location…"),error:true) }
            return
        }
        selected = nil
        UserDefaults.standard.removeObject(forKey: "ClientRoot")
        refreshInstalledAddons()
        pendingInstallDestination = target
        displayPath()
        let token = InstallCancellation(); installCancellation = token
        preparingVolume = true
        busy = true; downloadBar.isHidden = true; downloadBar.doubleValue = 0; updateButtons()
        badge.stringValue = L("PREPARING GAME VOLUME")
        log(L("Preparing the game installation volume…"))
        let currentLocale = locale
        let installer = CleanInstaller(core:core)
        let recorder = volumeDiagnostics
        DispatchQueue.global(qos:.userInitiated).async {
            let helper = Self.volumeHelper(recorder: recorder)
            let result = Result {
                let prepared = try recorder.operation("prepare") {
                    try helper.prepareInstallation(at: target, cancellation: token, progress: { message in
                        DispatchQueue.main.async { self.status.stringValue = message }
                    }, recordCreated: { record in
                        // Persist ownership before hdiutil creates any image and
                        // preserve every updated record if the process is stopped.
                        DispatchQueue.main.sync {
                            self.persistManagedVolume(record, installationPending: true)
                        }
                    })
                }
                DispatchQueue.main.sync {
                    if let record = prepared.record {
                        self.persistManagedVolume(record, destination: prepared.destination, installationPending: true)
                        self.managedVolumeUnavailable = false
                    }
                    self.pendingInstallDestination = prepared.destination
                    self.preparingVolume = false
                    self.downloadBar.isHidden = false
                    self.badge.stringValue = L("INSTALLING")
                    self.displayPath()
                    self.updateButtons()
                    self.log(L("Installing the bundled macOS client and downloading starter Data from Firestorm…"))
                }
                return try installer.install(to: prepared.destination, locale: currentLocale, cancellation: token) { item in
                    DispatchQueue.main.async {
                        guard self.installCancellation === token, !token.isCancelled else { return }
                        self.status.stringValue = item.message
                        self.downloadBar.doubleValue = item.fraction
                        self.detail.stringValue = self.downloadProgressDetail(item)
                    }
                }
            }
            DispatchQueue.main.async {
                let failedPreparingVolume = self.preparingVolume
                self.preparingVolume = false
                self.busy = false; self.installCancellation = nil; self.downloadBar.isHidden = true
                switch result {
                case .success(let installed):
                    self.saveSelection(installed)
                    self.badge.stringValue = L("READY TO PLAY")
                    self.log(L("Installed. Click Play to start Firestorm."))
                    self.detail.stringValue = Self.coldStartHint
                    self.refreshGuidance(offerWhenReady: true)
                case .failure(let error):
                    if !token.isCancelled { self.diagnostics.record(failedPreparingVolume ? .mountVolume : .install, error: error) }
                    if failedPreparingVolume, self.managedVolumeRecord != nil {
                        self.managedVolumeUnavailable = true
                        self.badge.stringValue = L("GAME VOLUME UNAVAILABLE")
                        self.displayPath()
                    } else {
                        self.badge.stringValue = L("INSTALL PAUSED")
                        self.detail.stringValue = L("Downloaded parts are saved. Keep the same game language and click Resume install or Install game to continue.")
                    }
                    self.log(error.localizedDescription, error: !token.isCancelled)
                }
                self.updateButtons()
            }
        }
    }
    @objc private func downloadFullData() {
        guard !busy, !updates.isPreparing, window.attachedSheet == nil else { return }
        guard gameProcess?.isRunning != true, game?.isTerminated != false, !LauncherCore.gameIsRunning() else {
            log(L("Close all running copies of World of Warcraft first."), error: true)
            return
        }
        if managedVolumeRecord != nil, !managedVolumeActionReady {
            mountManagedVolume(for: .fullDownload)
            return
        }
        guard let selected else { updateButtons(); return }
        guard guidanceRoot == selected.root, guidanceLocale == locale, let guidanceState else {
            refreshGuidance(offerWhenReady: true)
            return
        }
        let patch = guidanceState.updateAvailable
        if patch { offeredUpdatesThisSession.insert(guidanceState.identity) }
        let token = InstallCancellation()
        installCancellation = token
        busy = true
        downloadBar.isHidden = false
        downloadBar.doubleValue = 0
        badge.stringValue = L("DOWNLOADING GAME DATA")
        log(patch ? L("Downloading Firestorm game data 68974e…") : L("Preparing the full game data download from Firestorm…"))
        detail.stringValue = patch ? updateSummary : L("This optional download can be large. Keep World of Warcraft closed until it finishes, or pause to continue later.")
        updateButtons()
        let currentLocale = locale
        let backingVolume = managedDestination?.standardizedFileURL == selected.root.standardizedFileURL
            ? managedVolumeRecord?.imageURL.deletingLastPathComponent() : nil
        let managedRecord = managedVolumeRecord
        DispatchQueue.global(qos: .utility).async {
            let result = Result {
                let report: (InstallProgress) -> Void = { item in
                    DispatchQueue.main.async {
                        guard self.installCancellation === token, !token.isCancelled else { return }
                        self.status.stringValue = item.message
                        self.downloadBar.doubleValue = item.fraction
                        self.detail.stringValue = self.downloadProgressDetail(item)
                    }
                }
                if patch {
                    try GameDataUpdate().install(in: selected, cancellation: token, backingVolume: backingVolume, progress: report)
                } else {
                    try FullClientDownloader().download(in: selected, locale: currentLocale, cancellation: token, backingVolume: backingVolume, progress: report)
                }
            }
            let managedMountLost: Bool
            if case .failure = result, let record = managedRecord {
                managedMountLost = !Self.managedMountIsAvailable(record)
            } else { managedMountLost = false }
            DispatchQueue.main.async {
                self.busy = false
                self.installCancellation = nil
                self.downloadBar.isHidden = true
                self.badge.stringValue = L("READY TO PLAY")
                switch result {
                case .success:
                    self.pausedFullDataRoot = nil
                    self.log(patch ? L("Game data updated to 68974e. Ready to play.") : L("Full game data downloaded. Click Play to start Firestorm."))
                    self.detail.stringValue = patch ? "" : L("The full game data for the selected language is installed. Future server updates may require more downloads.")
                    self.guidanceState = nil
                    self.refreshGuidance(offerWhenReady: !patch)
                case .failure(let error):
                    if !patch {
                        self.pausedFullDataRoot = selected.root
                        self.badge.stringValue = L("FULL DATA DOWNLOAD PAUSED")
                    }
                    let lostCurrentMount = managedMountLost && self.managedVolumeRecord == managedRecord
                    if lostCurrentMount { self.markManagedVolumeUnavailable() }
                    if token.isCancelled {
                        self.log(patch ? L("Game update paused. Downloaded parts are saved.") : L("Full data download paused. Downloaded parts are saved."))
                    } else {
                        self.diagnostics.record(patch ? .gameDataUpdate : .fullDownload, error: error)
                        self.log(error.localizedDescription, error: true)
                    }
                    if !lostCurrentMount {
                        self.detail.stringValue = patch ? L("Click Install game update to resume. Keep World of Warcraft closed.") : token.isCancelled
                            ? L("Click Resume full data download to continue. Keep the same game language to reuse downloaded parts.")
                            : L("Downloaded parts are saved. Use Download log or Copy diagnostics for details, then resume with the same game language.")
                    }
                    if self.gameProcess?.isRunning == true || self.game?.isTerminated == false || LauncherCore.gameIsRunning() {
                        self.detail.stringValue += "\n" + L("Close all running copies of World of Warcraft first.")
                    }
                }
                self.updateButtons()
            }
        }
    }

    @objc private func pauseInstall() {
        guard !preparingVolume, let token = installCancellation, !token.isCancelled else { return }
        token.cancel()
        pause.isEnabled = false
        pause.title = clientTransferActive ? L("Cancelling…") : L("Pausing…")
        log(clientTransferActive ? L("Cancelling transfer. The original client will be kept.") : L("Pausing… Downloaded parts will be kept."))
    }
    private func work(_ diagnosticOperation: LauncherDiagnostics.Operation,
                      _ operation:@escaping (@escaping (String)->Void)throws->String,then:(()->Void)? = nil) {
        guard !busy, !updates.isPreparing else { return }
        busy = true; updateButtons()
        DispatchQueue.global(qos:.userInitiated).async {
            let result = Result { try operation { message in DispatchQueue.main.async { self.log(message) } } }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let message): self.log(message); then?()
                case .failure(let error):
                    self.diagnostics.record(diagnosticOperation, error: error)
                    self.log(error.localizedDescription, error: true)
                }
                self.updateButtons()
            }
        }
    }

    @objc private func choose() {
        let panel = NSOpenPanel(); panel.title = L("Choose a Midnight client folder with Data and _midnight_"); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.treatsFilePackagesAsDirectories = false
        panel.beginSheetModal(for:window) { response in
            guard response == .OK,let url = panel.url else { return }
            do { self.saveSelection(try GameInstallation.inspect(url)); self.verify() } catch {
                self.diagnostics.record(.selectClient, error: error)
                self.log(error.localizedDescription, error: true)
            }
        }
    }
    @objc private func verify() {
        if managedVolumeRecord != nil, !managedVolumeActionReady {
            mountManagedVolume(for: .verify)
            return
        }
        guard let selected else { updateButtons(); return }
        log(L("Verifying game client and launcher files…"))
        var patched = false
        work(.verify, { _ in let result = try self.core.check(selected); patched = result.patched; return result.message },then:{
            self.badge.stringValue = patched ? L("READY TO PLAY") : L("SETUP REQUIRED")
            self.refreshGuidance(offerWhenReady: true)
            self.refreshInstalledAddons()
        })
    }
    @objc private func repair() {
        guard let selected else { choose(); return }
        let currentLocale = locale
        work(.repair, { progress in try self.core.prepare(selected,locale:currentLocale,progress:progress); return L("Client repaired. The Firestorm profile is ready.") },then:{self.badge.stringValue = L("READY TO PLAY")})
    }
    @objc private func clone() {
        guard let source = selected else { choose(); return }
        let panel = NSSavePanel(); panel.title = L("Create a separate Firestorm installation"); panel.nameFieldStringValue = "Firestorm Midnight"; panel.canCreateDirectories = true
        panel.message = L("Choose a new folder on APFS. Game archives are cloned without downloading them again. Account data and cache are not copied.")
        panel.beginSheetModal(for:window) { response in
            guard response == .OK,let destination = panel.url else { return }
            let currentLocale = self.locale
            var created:GameInstallation?
            self.work(.clone, { progress in created = try self.core.cloneInstall(from:source,to:destination,locale:currentLocale,progress:progress); return L("Separate client installed and selected for launch.") },then:{if let created { self.saveSelection(created); self.badge.stringValue = L("READY TO PLAY") }})
        }
    }
    @objc private func restore() {
        guard let selected else { return }
        let alert = NSAlert(); alert.messageText = L("Restore the previous client?"); alert.informativeText = L("This restores the game application and Firestorm settings from the latest backup. Game archives stay in place."); alert.addButton(withTitle:L("Restore")); alert.addButton(withTitle:L("Cancel"))
        alert.beginSheetModal(for:window) { response in guard response == .alertFirstButtonReturn else { return }; self.work(.restore, { progress in try self.core.restoreLatest(selected,progress:progress); return L("Previous client and settings restored.") },then:{self.badge.stringValue = L("VERIFY CLIENT")}) }
    }
    @objc private func removeClient() {
        guard !busy, !updates.isPreparing, window.attachedSheet == nil else { return }
        guard gameProcess?.isRunning != true, game?.isTerminated != false, !LauncherCore.gameIsRunning() else {
            log(L("Close all running copies of World of Warcraft first."), error: true)
            return
        }
        if let record = managedVolumeRecord {
            prepareImageRemoval(record)
            return
        }
        guard let selected else { return }
        let target: LauncherCore.RemovalTarget
        do {
            target = try core.removalTarget(for: selected)
        } catch {
            diagnostics.record(.removeClient, error: error)
            log(error.localizedDescription, error: true)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Move this game client to the Trash?")
        alert.informativeText = LF("The entire game folder, including Data, settings, add-ons, and backups, will be moved to the Trash.\n\n%@", target.root.path)
            + "\n\n" + L("Changed files and additional files inside the game folder are included. Empty the Trash to free disk space.")
        alert.addButton(withTitle: L("Cancel"))
        let move = alert.addButton(withTitle: L("Move to Trash"))
        move.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn,
                  self.selected?.root == selected.root else { return }
            self.work(.removeClient, { _ in
                try self.core.trashClient(selected, confirmed: target)
                return L("Game client moved to the Trash.")
            }, then: {
                self.finishClientRemoval()
            })
        }
    }

    private func prepareImageRemoval(_ record: APFSGameVolume.Record) {
        busy = true
        log(L("Checking the game image for removal…"))
        updateButtons()
        let recorder = volumeDiagnostics
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Self.volumeHelper(recorder: recorder).removalTarget(for: record) }
            DispatchQueue.main.async {
                self.busy = false
                self.updateButtons()
                guard self.managedVolumeRecord == record else { return }
                switch result {
                case .failure(let error):
                    self.diagnostics.record(.removeClient, error: error)
                    self.log(error.localizedDescription, error: true)
                case .success(let target): self.confirmImageRemoval(record, target: target)
                }
            }
        }
    }

    private func confirmImageRemoval(_ record: APFSGameVolume.Record, target: APFSGameVolume.RemovalTarget) {
        guard !busy, !updates.isPreparing, window.attachedSheet == nil, managedVolumeRecord == record else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Move the game image to the Trash?")
        alert.informativeText = LF("The entire launcher-created APFS image, including all game data, settings, add-ons, backups and additional files inside it, will be moved to the Trash together with its ownership files.\n\n%@\n\nEmpty the Trash to free disk space.", target.imageURL.path)
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Move to Trash")).keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn, self.managedVolumeRecord == record else { return }
            let recorder = self.volumeDiagnostics
            self.work(.removeClient, { _ in
                do {
                    try recorder.operation("remove_image") {
                        try Self.volumeHelper(recorder: recorder).trash(record, confirmed: target)
                    }
                } catch {
                    let mounted = Self.managedMountIsAvailable(record)
                    DispatchQueue.main.async {
                        if !mounted, self.managedVolumeRecord == record { self.markManagedVolumeUnavailable() }
                    }
                    throw error
                }
                return L("Game image and ownership files moved to the Trash.")
            }, then: {
                UserDefaults.standard.set(record.requestedDestinationPath, forKey: "InstallDestination")
                self.finishClientRemoval()
            })
        }
    }

    private func finishClientRemoval() {
        clearManagedVolumeSelection()
        selected = nil
        clearGuidance()
        pendingInstallDestination = nil
        pausedFullDataRoot = nil
        addons.clearOperationNotice()
        refreshInstalledAddons()
        game = nil
        gameProcess = nil
        UserDefaults.standard.removeObject(forKey: "ClientRoot")
        badge.stringValue = L("NO GAME SELECTED")
        displayPath()
    }
    @objc private func copyDiagnostics() {
        guard let record = managedVolumeRecord, !preparingVolume else {
            copyDiagnosticsReport()
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let mounted = Self.managedMountIsAvailable(record)
            DispatchQueue.main.async {
                guard self.managedVolumeRecord == record else { self.copyDiagnosticsReport(); return }
                if !mounted, !self.busy { self.markManagedVolumeUnavailable() }
                self.copyDiagnosticsReport(managedMountAvailable: mounted)
            }
        }
    }

    private func diagnosticsReport(managedMountAvailable: Bool? = nil) -> String {
        var report = diagnostics.report(launcherVersion: launcherVersion, gameVersion: selected?.version,
                                        realmStatus: realmStatus.diagnosticsStatus, loginStatus: loginDiagnosticsStatus,
                                        launcherBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let downloadSummary = selected.flatMap { FullDownloadTrace.summary(in: $0) }
            ?? fullDownloadDiagnosticRoot.flatMap { FullDownloadTrace.summary(for: $0) }
        if let summary = downloadSummary {
            report += "\n\n" + L("Last full data download:") + "\n" + summary
        }
        if let record = managedVolumeRecord {
            let imageAvailable = FileManager.default.fileExists(atPath: record.imageURL.path)
            let available = managedMountAvailable ?? !managedVolumeUnavailable
            let availability = preparingVolume ? "Preparing" : (available ? "Available" : "Unavailable")
            report += "\n\nManaged APFS game volume: " + availability
            report += "\nImage file: " + (imageAvailable ? "Available" : "Unavailable")
            report += "\nBacking drive: " + (FileManager.default.fileExists(atPath: record.backingDirectory.path) ? "Available" : "Unavailable")
        }
        if let summary = volumeDiagnostics.summary() {
            report += "\n\n" + summary
        }
        return report
    }

    private func copyDiagnosticsReport(managedMountAvailable: Bool? = nil) {
        let report = diagnosticsReport(managedMountAvailable: managedMountAvailable)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(report, forType: .string) {
            log(L("Diagnostics copied."))
        } else {
            log(L("Could not copy diagnostics."), error: true)
        }
    }
    @objc private func launch() {
        guard !busy, !updates.isPreparing, !launchNoticeVisible, window.attachedSheet == nil else { return }
        if managedVolumeRecord != nil, !managedVolumeActionReady {
            mountManagedVolume(for: .launch)
            return
        }
        if pendingInstallDestination != nil { installGame(); return }
        guard let selected else { installGame(); return }
        if let process = gameProcess, process.isRunning,
           process.executableURL == selected.app.appendingPathComponent("Contents/MacOS/World of Warcraft") {
            NSRunningApplication(processIdentifier: process.processIdentifier)?.activate(options: [])
            updateButtons()
            return
        }
        if let running = NSWorkspace.shared.runningApplications.first(where:{$0.bundleURL?.standardizedFileURL == selected.app.standardizedFileURL && !$0.isTerminated}) { game = running; running.activate(options:[]); updateButtons(); return }
        if guidanceRoot != selected.root || guidanceLocale != locale || guidanceState == nil {
            refreshGuidance(then: { [weak self] in self?.beginGameLaunch(selected) })
            return
        }
        beginGameLaunch(selected)
    }

    private func beginGameLaunch(_ game: GameInstallation) {
        guard selected?.root == game.root, !busy, !updates.isPreparing,
              !launchNoticeVisible, window.attachedSheet == nil else { return }
        if offerFullDataIfNeeded(launchAfterDeclining: true) { return }
        prepareAndLaunch(game)
    }
    /// The marker is present for starter installs and repaired older starter
    /// stores. Its creation date distinguishes a fresh reinstall at the same path.
    private func coldStartNoticeIdentity(for game:GameInstallation)->String? {
        if guidanceRoot == game.root, guidanceLocale == locale, guidanceState?.fullDataInstalled == true { return nil }
        let marker = game.root.appendingPathComponent("Data/data/.firestorm-index-format")
        guard let attributes = try? marker.resourceValues(forKeys:[.isRegularFileKey,.creationDateKey,.contentModificationDateKey]),
              attributes.isRegularFile == true else { return nil }
        let date = attributes.creationDate ?? attributes.contentModificationDate ?? Date(timeIntervalSince1970:0)
        return game.root.resolvingSymlinksInPath().standardizedFileURL.path + "|" + String(date.timeIntervalSince1970)
    }
    private func prepareAndLaunch(_ selected:GameInstallation) {
        let currentLocale = locale
        work(.prepareLaunch, { progress in
            try self.core.withAddonInstallation(selected) {
                try FirestormAddonInstaller.recoverPendingUpdates(in: selected)
            }
            try self.core.prepare(selected,locale:currentLocale,progress:progress)
            return L("Launching game…")
        },then:{self.openGame(selected)})
    }
    private func openGame(_ selected:GameInstallation) {
        let starterInstall = coldStartNoticeIdentity(for:selected) != nil
        busy = true; updateButtons()
        if starterInstall {
            detail.stringValue = Self.coldStartHint
            log(L("Starting WoW. The first launch may take around 10 minutes before a window appears…"))
        } else { log(L("Starting WoW…")) }
        do {
            let process = try core.launch(selected)
            gameProcess = process
            game = NSRunningApplication(processIdentifier: process.processIdentifier)
            log(starterInstall ? L("Game process started. If no window is visible yet, please wait while startup finishes.") : L("Game process started. Sign in from the World of Warcraft window."))
            badge.stringValue = L("GAME RUNNING")
        } catch {
            gameProcess = nil
            game = nil
            diagnostics.record(.gameLaunch, error: error)
            log(error.localizedDescription,error:true)
        }
        busy = false; updateButtons()
    }
    private func observeGame() {
        if let process = gameProcess {
            if process.isRunning {
                game = NSRunningApplication(processIdentifier: process.processIdentifier)
                return
            }
            gameProcess = nil
            game = nil
            if process.terminationStatus != 0 {
                diagnostics.record(.gameExit, code: Int(process.terminationStatus))
            }
            if !busy {
                let status = process.terminationStatus
                log(status == 0 ? L("The game has exited.") : LF("The game exited with code %d. Open Logs to inspect GameLaunch.log.", status), error: status != 0)
                badge.stringValue = idleGameBadge
                updateButtons()
            }
            return
        }
        if let game,game.isTerminated { self.game = nil; if !busy { log(L("The game has exited.")); badge.stringValue = idleGameBadge; updateButtons() } }
        // A separately launched WoW can block preload without being tracked in
        // gameProcess. Refresh that restriction when it exits as well.
        if !busy {
            updateButtons()
            if pendingGuidanceOffer { offerFullDataIfNeeded() }
            if !addonInventoryScanning, !updates.isPreparing, !managedVolumeUnavailable,
               window.isVisible, let selected,
               Date() >= addonInventoryRetryAfter,
               addonMonitor.needsCheck(identity: selected.root.standardizedFileURL.path) {
                refreshInstalledAddons()
            }
        }
    }
    @objc private func openFolder() {
        if let target = pendingInstallDestination { NSWorkspace.shared.open(CleanInstaller.stagingDirectory(for:target)) }
        else if let selected { NSWorkspace.shared.open(selected.root) }
    }
    @objc private func openLogs() {
        // Manage and Help both lead to the selected game's session logs.
        withMountedLogAccess {
            guard let selected = self.selected else {
                self.showLogNotice(L("Install or locate a game client first. For installation details, choose Manage → Download log."))
                return
            }
            guard let folder = LauncherDiagnostics.gameLogFolder(for: selected),
                  NSWorkspace.shared.open(folder) else {
                self.showLogNotice(L("Could not open _midnight_/Logs. Launch the game once to create the folder, then try again."))
                return
            }
        }
    }

    @objc private func openDownloadLog() {
        if guidanceState?.updateAvailable == true, let root = selected?.root {
            let log = root.appendingPathComponent(GameDataUpdate.stageName + "/downloads/download.log")
            if (try? LauncherCore.ensureMutablePath(log, root: root)) != nil, revealLogFile(log) { return }
        }
        // The local copy stays accessible when the external drive is offline.
        if pendingInstallDestination == nil, let root = fullDownloadDiagnosticRoot,
           revealLogFile(FullDownloadTrace.logURL(for: root)) { return }
        withMountedLogAccess {
            if let target = self.pendingInstallDestination {
                let stage = CleanInstaller.stagingDirectory(for: target)
                if self.revealLogFile(stage.appendingPathComponent("downloads/download.log")) { return }
            } else if let game = self.selected, let folder = LauncherDiagnostics.gameLogFolder(for: game),
                      self.revealLogFile(folder.appendingPathComponent("full-download.log")) { return }
            self.showLogNotice(L("No download log has been created yet."))
        }
    }

    @objc private func revealVolumeOperationLog() {
        if !revealLogFile(volumeDiagnostics.logURL) {
            showLogNotice(L("The volume operation log is not available yet. Use Copy diagnostics to share the current status."))
        }
    }

    private func revealLogFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return false }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return true
    }

    private func showLogNotice(_ message: String) {
        // The game status line is hidden on the Help tab.
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("Logs")
        alert.informativeText = message
        alert.addButton(withTitle: L("OK"))
        alert.beginSheetModal(for: window)
    }

    private func withMountedLogAccess(_ action: @escaping () -> Void) {
        guard !preparingVolume else {
            showLogNotice(L("The game volume is being prepared. Try again shortly or choose Manage → APFS volume log."))
            return
        }
        guard let record = managedVolumeRecord else { action(); return }
        let expectedRoot = selected?.root
        let pending = pendingInstallDestination
        DispatchQueue.global(qos: .utility).async {
            let mounted = Self.managedMountIsAvailable(record)
            DispatchQueue.main.async {
                guard self.managedVolumeRecord == record, self.selected?.root == expectedRoot,
                      self.pendingInstallDestination == pending, !self.preparingVolume else { return }
                guard mounted else {
                    if !self.busy { self.markManagedVolumeUnavailable() }
                    self.showLogNotice(L("The game volume is unavailable. Reconnect the drive and click Verify, or choose Manage → APFS volume log."))
                    return
                }
                action()
            }
        }
    }

    @objc private func clearCache() {
        guard let selected,!LauncherCore.gameIsRunning() else { log(L("Close World of Warcraft first."),error:true); return }
        let cache = selected.product.appendingPathComponent("Cache")
        guard FileManager.default.fileExists(atPath:cache.path) else { log(L("The cache is already empty.")); return }
        do {
            let real = cache.resolvingSymlinksInPath().standardizedFileURL
            guard real.path.hasPrefix(selected.product.path + "/") else { throw NSError(domain:"Launcher",code:1,userInfo:[NSLocalizedDescriptionKey:L("The cache is outside the selected game folder.")]) }
            let backup = selected.product.appendingPathComponent("Cache.saved-\(UUID().uuidString)")
            try FileManager.default.moveItem(at:cache,to:backup)
            log(L("Cache reset. The previous cache folder is saved beside the game."))
        } catch {
            diagnostics.record(.resetCache, error: error)
            log(error.localizedDescription, error: true)
        }
    }
    @objc private func openSite() { NSWorkspace.shared.open(URL(string:"https://firestorm-servers.com/en/welcome")!) }
    @objc private func openDownloads() { NSWorkspace.shared.open(URL(string:"https://firestorm-servers.com/en/play")!) }
    @objc private func about() {
        let a = NSAlert(); a.messageText = "Firestorm Launcher \(launcherVersion)"
        a.informativeText = L("Community launcher for Midnight 12.0.7.68974.\nIntel & Apple Silicon · macOS 14 or later.\n\nIncludes the supplied macOS client, backups, recovery, and the Silvermoon connection profile. Use a separate game copy for Firestorm.\n\nInstall game data from Firestorm or choose an existing installation. New game builds and a full scan of all game archives are not supported. Enter your password only in the game.")
        a.addButton(withTitle: L("OK"))
        a.addButton(withTitle: L("Check for updates…"))
        a.beginSheetModal(for:window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.updates.checkForUpdates()
        }
    }
    private func checkNetwork() {
        connection?.cancel()
        let host = FirestormRouting.shared.portal.host
        let c = NWConnection(host: NWEndpoint.Host(host), port: 1119, using: .tcp)
        connection = c
        loginDiagnosticsStatus = .checking
        network.stringValue = L("●  Checking login endpoint…")
        network.textColor = muted
        network.toolTip = host
        // A previous region's late callback must never update the new probe.
        c.stateUpdateHandler = { [weak self, weak c] state in
            DispatchQueue.main.async {
                guard let self, let c, self.connection === c else { return }
                switch state {
                case .ready:
                    self.loginDiagnosticsStatus = .reachable
                    self.network.stringValue = L("●  Login endpoint reachable")
                    self.network.textColor = .systemGreen
                case .failed:
                    self.loginDiagnosticsStatus = .unavailable
                    self.network.stringValue = L("●  Login endpoint unavailable")
                default: return
                }
                self.connection = nil
                c.cancel()
            }
        }
        c.start(queue: DispatchQueue.global(qos: .utility))
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak c] in
            guard let self, let c, self.connection === c else { return }
            self.connection = nil
            c.cancel()
            self.loginDiagnosticsStatus = .timedOut
            self.network.stringValue = L("●  Login endpoint did not respond")
        }
    }
}
