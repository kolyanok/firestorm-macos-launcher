import AppKit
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

final class HeroView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(colors: [NSColor(calibratedRed: 0.14, green: 0.19, blue: 0.28, alpha: 1),
                            NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.15, alpha: 1)])?.draw(in: bounds, angle: 25)
        let w = bounds.width, h = bounds.height
        for i in 0..<8 {
            let r = CGFloat(36 + i * 19)
            NSColor(calibratedRed: 0.98, green: 0.51, blue: 0.17, alpha: 0.018).setFill()
            NSBezierPath(ovalIn: NSRect(x: w - 132 - r, y: h * 0.53 - r, width: r * 2, height: r * 2)).fill()
        }
        let mountain = NSBezierPath()
        mountain.move(to: NSPoint(x: w * 0.44, y: 0))
        for p in [NSPoint(x:w*0.62,y:h*0.43),NSPoint(x:w*0.69,y:h*0.3),NSPoint(x:w*0.78,y:h*0.7),NSPoint(x:w*0.92,y:h*0.19),NSPoint(x:w,y:h*0.36),NSPoint(x:w,y:0)] { mountain.line(to:p) }
        mountain.close()
        NSColor(calibratedRed:0.06,green:0.075,blue:0.12,alpha:0.9).setFill()
        mountain.fill()
        let mark = NSImage(systemSymbolName: "flame.fill", accessibilityDescription: nil)
        mark?.isTemplate = false
        if let mark {
            let rect = NSRect(x:w-178,y:52,width:88,height:113)
            mark.draw(in:rect,from:.zero,operation:.sourceOver,fraction:0.24)
        }
    }
}

private final class LauncherScrollDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private enum Pane: Int {
        case game
        case addons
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
    private var activePane: Pane = .game
    private var gamePane: NSScrollView?
    private var addonInventoryRequest = UUID()
    private var path = NSTextField(wrappingLabelWithString: L("Choose an existing game folder containing Data and _midnight_."))
    private var status = NSTextField(wrappingLabelWithString: L("Install the game or choose an existing client to begin."))
    private var network = NSTextField(labelWithString: L("●  Checking login endpoint…"))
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
    private static var defaultHint: String { L("The macOS client is included. Install downloads ~297 MB of starter data from Firestorm; more world assets stream while you play. Use Download full game data to preload them.") }
    private var play = NSButton(title: L("Play"), target: nil, action: nil)
    private var mutationButtons: [NSButton] = []
    private var removeClientButton: NSButton?
    private var fullDataButton: NSButton?
    private var pausedFullDataRoot: URL?
    private let localeIDs = ["ruRU", "enUS", "enGB", "deDE", "frFR", "esES"]
    private var messages = [String]()

    func applicationDidFinishLaunching(_ notification: Notification) {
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
        if busy || (updates.isPreparing && !updates.replacementStarted) { NSSound.beep(); return .terminateCancel }
        return .terminateNow
    }
    func windowShouldClose(_ sender:NSWindow)->Bool { !busy && !updates.isPreparing }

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

    private func buildWindow() {
        if window == nil {
            window = NSWindow(contentRect:NSRect(x:0,y:0,width:1050,height:740),styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
        }
        mutationButtons.removeAll()
        news.removeFromSuperview()
        realmStatus.removeFromSuperview()
        fixes.removeFromSuperview()
        updates.removeFromSuperview()
        addons.removeFromSuperview()
        // Fresh controls let AppKit recreate intrinsic sizing and wrapping constraints.
        // Installation, download and running-game state live on the controller.
        path = NSTextField(wrappingLabelWithString: L("Choose an existing game folder containing Data and _midnight_."))
        status = NSTextField(wrappingLabelWithString: L("Install the game or choose an existing client to begin."))
        network = NSTextField(labelWithString: L("●  Checking login endpoint…"))
        badge = NSTextField(labelWithString: L("NO GAME SELECTED"))
        detail = NSTextField(wrappingLabelWithString: "")
        language = NSPopUpButton()
        interfaceLanguage = NSPopUpButton()
        progress = NSProgressIndicator()
        downloadBar = NSProgressIndicator()
        pause = NSButton(title: L("Pause"), target: nil, action: nil)
        play = NSButton(title: L("Play"), target: nil, action: nil)
        window.title = "Firestorm Launcher"
        window.appearance = NSAppearance(named:.darkAqua)
        window.delegate = self
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(calibratedRed:0.055,green:0.067,blue:0.09,alpha:1)
        let content = NSView(); window.contentView = content
        let sidebar = Surface(NSColor(calibratedRed:0.075,green:0.086,blue:0.11,alpha:1))
        sidebar.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(sidebar)
        NSLayoutConstraint.activate([sidebar.leadingAnchor.constraint(equalTo:content.leadingAnchor),sidebar.topAnchor.constraint(equalTo:content.topAnchor),sidebar.bottomAnchor.constraint(equalTo:content.bottomAnchor),sidebar.widthAnchor.constraint(equalToConstant:225)])
        let flame = label("♨",size:40,weight:.bold,color:amber)
        let brand = label("FIRESTORM",size:18,weight:.heavy)
        let edition = label(LF("MACOS LAUNCHER  /  %@", launcherVersion),size:10,weight:.semibold,color:muted)
        let gameTab = Surface(NSColor(calibratedRed:0.19,green:0.15,blue:0.13,alpha:1),radius:9)
        let tabText = column([label("WORLD OF WARCRAFT",size:9,weight:.bold,color:amber),label("Midnight",size:18,weight:.semibold)],spacing:5)
        pin(tabText,in:gameTab,insets:14)
        let links = column([button(L("Install game"),#selector(installGame)),button(L("Install location…"),#selector(chooseInstallLocation)),button(L("Firestorm website ↗"),#selector(openSite)),button(L("About launcher"),#selector(about))],spacing:10)
        interfaceLanguage.removeAllItems()
        interfaceLanguage.addItems(withTitles: [L("Automatic"), "English", "Русский"])
        let savedInterfaceLanguage = UserDefaults.standard.string(forKey: "LauncherLanguage") ?? "auto"
        interfaceLanguage.selectItem(at: interfaceLanguageIDs.firstIndex(of: savedInterfaceLanguage) ?? 0)
        interfaceLanguage.target = self
        interfaceLanguage.action = #selector(interfaceLanguageChanged)
        interfaceLanguage.setAccessibilityLabel(L("Interface language"))
        let interfacePreferences = column([label(L("Interface language"), size:12, color:muted), interfaceLanguage], spacing:6)
        let side = column([flame,brand,edition,label(L("LIBRARY"),size:10,weight:.bold,color:muted),gameTab,realmStatus,links,interfacePreferences],spacing:14)
        side.setCustomSpacing(30,after:edition)
        sidebar.addSubview(side); side.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([side.leadingAnchor.constraint(equalTo:sidebar.leadingAnchor,constant:20),side.trailingAnchor.constraint(equalTo:sidebar.trailingAnchor,constant:-18),side.topAnchor.constraint(equalTo:sidebar.topAnchor,constant:30),gameTab.widthAnchor.constraint(equalTo:side.widthAnchor),realmStatus.widthAnchor.constraint(equalTo:side.widthAnchor)])
        let foot = label(L("Intel & Apple Silicon · macOS 14+\nCommunity launcher"),size:10,color:muted)
        sidebar.addSubview(foot); foot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([foot.leadingAnchor.constraint(equalTo:sidebar.leadingAnchor,constant:20),foot.bottomAnchor.constraint(equalTo:sidebar.bottomAnchor,constant:-22)])

        let hero = HeroView(); hero.wantsLayer = true; hero.layer?.cornerRadius = 14; hero.layer?.masksToBounds = true
        let heroText = column([label("WORLD OF WARCRAFT",size:11,weight:.bold,color:amber),label("MIDNIGHT",size:46,weight:.heavy),label(L("Your journey to Silvermoon"),size:16,color:.secondaryLabelColor),label(L("12.0.7.68974  ·  Native macOS client"),size:11,color:muted)],spacing:8)
        hero.addSubview(heroText); heroText.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([hero.heightAnchor.constraint(equalToConstant:140),heroText.leadingAnchor.constraint(equalTo:hero.leadingAnchor,constant:26),heroText.centerYAnchor.constraint(equalTo:hero.centerYAnchor)])
        network.font = .systemFont(ofSize:11); network.textColor = muted
        badge.font = .systemFont(ofSize:10,weight:.bold); badge.textColor = amber
        let clientCard = Surface(NSColor(calibratedRed:0.09,green:0.106,blue:0.14,alpha:1),radius:12)
        path.font = .systemFont(ofSize:11); path.textColor = muted; path.isSelectable = true; path.maximumNumberOfLines = 2; path.lineBreakMode = .byTruncatingMiddle
        let choose = button(L("Locate game…"),#selector(choose))
        let finder = button(L("Show folder"),#selector(openFolder))
        let check = button(L("Verify"),#selector(verify))
        let remove = button(L("Remove client…"), #selector(removeClient))
        removeClientButton = remove
        let fullData = button(L("Download full game data"), #selector(downloadFullData))
        fullDataButton = fullData
        let cardStack = column([row([label(L("Game client"),size:15,weight:.semibold),badge],spacing:18),path,row([choose,check,finder]),row([fullData,remove])],spacing:12)
        pin(cardStack,in:clientCard,insets:18)
        language.removeAllItems()
        language.addItems(withTitles:[L("Russian"), L("English (US)"), L("English (UK)"), L("German"), L("French"), L("Spanish")])
        let savedLocale = UserDefaults.standard.string(forKey:"GameLocale") ?? "enUS"
        language.selectItem(at:localeIDs.firstIndex(of:savedLocale) ?? 0)
        language.target = self; language.action = #selector(localeChanged)
        let actions = row([button(L("Repair client"),#selector(repair)),button(L("Create separate copy…"),#selector(clone)),button(L("Restore backup"),#selector(restore))])
        let logsButton = button(L("Logs"), #selector(openLogs))
        mutationButtons.removeAll { $0 === logsButton }
        let prefs = row([label(L("Game language"),size:12,color:muted),language,logsButton,button(L("Reset cache"),#selector(clearCache))],spacing:12)
        let diagnosticsButton = button(L("Copy diagnostics"), #selector(copyDiagnostics))
        mutationButtons.removeAll { $0 === diagnosticsButton }
        status.font = .systemFont(ofSize:13,weight:.medium); status.isSelectable = true; status.maximumNumberOfLines = 3
        detail.font = .systemFont(ofSize:10); detail.textColor = muted; detail.maximumNumberOfLines = 2
        detail.stringValue = Self.defaultHint
        progress.style = .spinning; progress.controlSize = .small; progress.isDisplayedWhenStopped = false
        downloadBar.style = .bar; downloadBar.isIndeterminate = false; downloadBar.minValue = 0; downloadBar.maxValue = 1; downloadBar.isHidden = true
        pause.title = L("Pause")
        pause.target = self; pause.action = #selector(pauseInstall); pause.bezelStyle = .rounded; pause.isHidden = true
        play.target = self; play.action = #selector(launch); play.bezelStyle = .rounded; play.controlSize = .large; play.bezelColor = amber; play.contentTintColor = .black; play.font = .systemFont(ofSize:18,weight:.bold); play.keyEquivalent = "\r"
        let bottom = row([progress,play,pause],spacing:12)
        // Browsing news can extend the page without moving Play or installation
        // progress offscreen. The document remains top-aligned on small displays.
        let main = column([row([label(L("GAMES  /  MIDNIGHT"),size:11,weight:.bold,color:muted),network],spacing:34),updates,hero,news,clientCard,actions,prefs,diagnosticsButton,fixes],spacing:12)
        main.detachesHiddenViews = true
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let document = LauncherScrollDocument()
        scroll.documentView = document
        document.addSubview(main)
        document.translatesAutoresizingMaskIntoConstraints = false
        main.translatesAutoresizingMaskIntoConstraints = false
        let navigation = NSSegmentedControl(labels: [L("Game"), L("Add-ons")], trackingMode: .selectOne,
                                            target: self, action: #selector(changePane(_:)))
        navigation.selectedSegment = activePane.rawValue
        navigation.translatesAutoresizingMaskIntoConstraints = false
        navigation.setAccessibilityLabel(L("Launcher section"))
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pin(scroll, in: pane)
        pin(addons, in: pane)
        gamePane = scroll
        let footer = column([status,detail,downloadBar,bottom],spacing:8)
        content.addSubview(navigation)
        content.addSubview(pane)
        content.addSubview(footer); footer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo:sidebar.trailingAnchor,constant:28),
            pane.trailingAnchor.constraint(equalTo:content.trailingAnchor,constant:-28),
            navigation.leadingAnchor.constraint(equalTo:pane.leadingAnchor),
            navigation.topAnchor.constraint(equalTo:content.topAnchor,constant:25),
            pane.topAnchor.constraint(equalTo:navigation.bottomAnchor,constant:12),
            pane.bottomAnchor.constraint(equalTo:footer.topAnchor,constant:-16),
            footer.leadingAnchor.constraint(equalTo:pane.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo:pane.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo:content.bottomAnchor,constant:-22),
            document.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor),
            main.leadingAnchor.constraint(equalTo:document.leadingAnchor),
            main.trailingAnchor.constraint(equalTo:document.trailingAnchor),
            main.topAnchor.constraint(equalTo:document.topAnchor),
            main.bottomAnchor.constraint(equalTo:document.bottomAnchor),
            hero.widthAnchor.constraint(equalTo:main.widthAnchor),
            updates.widthAnchor.constraint(equalTo:main.widthAnchor),
            news.widthAnchor.constraint(equalTo:main.widthAnchor),
            fixes.widthAnchor.constraint(equalTo:main.widthAnchor),
            clientCard.widthAnchor.constraint(equalTo:main.widthAnchor),
            path.widthAnchor.constraint(equalTo:cardStack.widthAnchor),
            status.widthAnchor.constraint(equalTo:footer.widthAnchor),
            detail.widthAnchor.constraint(equalTo:footer.widthAnchor),
            downloadBar.widthAnchor.constraint(equalTo:footer.widthAnchor),
            play.widthAnchor.constraint(equalToConstant:188),
            play.heightAnchor.constraint(equalToConstant:44),
        ])
        news.reload(language: LauncherLocalization.language)
        realmStatus.reload(language: LauncherLocalization.language)
        fixes.reload(language: LauncherLocalization.language)
        updates.refreshLocalization()
        addons.refreshLocalization()
        displayPane()
        updateButtons()
    }

    @objc private func changePane(_ sender: NSSegmentedControl) {
        guard let pane = Pane(rawValue: sender.selectedSegment) else { return }
        activePane = pane
        displayPane()
    }

    private func displayPane() {
        let showsAddons = activePane == .addons
        gamePane?.isHidden = showsAddons
        addons.isHidden = !showsAddons
        play.keyEquivalent = showsAddons ? "" : "\r"
        if showsAddons { addons.loadIfNeeded() }
        refreshInstalledAddons()
    }

    private func refreshInstalledAddons() {
        let request = UUID()
        addonInventoryRequest = request
        addons.setInstalledAddons(nil)
        guard activePane == .addons, let selected else { return }
        DispatchQueue.global(qos: .utility).async {
            let ids = FirestormInstalledAddons.ids(in: selected)
            DispatchQueue.main.async {
                guard self.addonInventoryRequest == request else { return }
                self.addons.setInstalledAddons(ids)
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
        displayPath()
        if pendingInstallDestination != nil {
            detail.stringValue = L("Downloaded parts are saved. Keep the same game language and click Resume install or Install game to continue.")
        }
        Launcher.updateMenu()
        log(L("Interface language changed."))
    }

    private var locale:String { localeIDs[max(0,language.indexOfSelectedItem)] }
    @objc private func localeChanged() { UserDefaults.standard.set(locale,forKey:"GameLocale"); log(LF("Game language selected: %@.", language.titleOfSelectedItem ?? locale)) }
    private var installDestination:URL { UserDefaults.standard.string(forKey:"InstallDestination").map { URL(fileURLWithPath:$0,isDirectory:true) } ?? CleanInstaller.defaultDestination }
    private func displayPath() {
        if managedVolumeUnavailable, let record = managedVolumeRecord {
            path.stringValue = LF("APFS game image: %@", record.imageURL.path)
        } else if let pendingInstallDestination { path.stringValue = LF("Install location: %@", pendingInstallDestination.path) }
        else { path.stringValue = selected?.root.path ?? LF("Install location: %@", installDestination.path) }
        path.toolTip = path.stringValue
        if managedVolumeUnavailable, let record = managedVolumeRecord {
            if FileManager.default.fileExists(atPath: record.imageURL.path) {
                detail.stringValue = L("The drive and game image are available, but the APFS game volume could not be mounted. Click Play or Verify to retry, or open Logs for details. The image is kept.")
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
        for b in mutationButtons { b.isEnabled = controlsEnabled }
        removeClientButton?.isEnabled = controlsEnabled && (selected != nil || managedVolumeRecord != nil)
        let anyGameIsRunning = gameProcess?.isRunning == true || game?.isTerminated == false || LauncherCore.gameIsRunning()
        let managedFullResume = managedVolumeRecord != nil && pausedFullDataRoot != nil
        let fullDataRoot = selected?.root ?? (managedVolumeRecord != nil ? managedDestination : nil)
        fullDataButton?.isEnabled = controlsEnabled && (selected != nil || managedFullResume) && !anyGameIsRunning
        fullDataButton?.title = fullDataRoot == pausedFullDataRoot && pausedFullDataRoot != nil ? L("Resume full data download") : L("Download full game data")
        fullDataButton?.toolTip = anyGameIsRunning ? L("Close all running copies of World of Warcraft first.") : L("Download about 130 GB from Firestorm for the selected language. Requires APFS and about 132 GB of additional free space. Small macOS-specific assets may still stream. Close World of Warcraft first. Downloads resume if interrupted.")
        language.isEnabled = controlsEnabled
        interfaceLanguage.isEnabled = controlsEnabled
        play.isEnabled = controlsEnabled
        if preparingVolume { play.title = L("Preparing volume…") }
        else if managedVolumeUnavailable, managedVolumeRecord != nil { play.title = L("Retry volume") }
        else if pendingInstallDestination != nil { play.title = installCancellation == nil ? L("Resume install") : L("Installing…") }
        else { play.title = selected == nil ? L("Install") : (gameProcess?.isRunning == true || game?.isTerminated == false ? L("Return to game") : L("Play")) }
        pause.isHidden = installCancellation == nil
        pause.isEnabled = !preparingVolume && (installCancellation.map { !$0.isCancelled } ?? false)
        pause.title = preparingVolume ? L("Preparing volume…") : (installCancellation?.isCancelled == true ? L("Pausing…") : L("Pause"))
        if busy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        let trackedGameIsRunning = gameProcess?.isRunning == true || game?.isTerminated == false
        addons.setInstallationAvailable(controlsEnabled && selected != nil && !trackedGameIsRunning)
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

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result { try FirestormAddonRemoval.target(id: addon.id, in: selected) }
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
                        DispatchQueue.global(qos: .userInitiated).async {
                            let result = Result {
                                try FirestormAddonRemoval.trash(target, in: selected, core: self.core)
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
                        let size = ByteCountFormatter.string(fromByteCount:item.completedBytes,countStyle:.file)
                        let total = ByteCountFormatter.string(fromByteCount:item.totalBytes,countStyle:.file)
                        let speed = item.bytesPerSecond > 0 ? " · " + ByteCountFormatter.string(fromByteCount:Int64(item.bytesPerSecond),countStyle:.file) + L("/s") : ""
                        self.detail.stringValue = LF("%@ / %@%@ · Downloads resume if interrupted.", size, total, speed)
                    }
                }
            }
            DispatchQueue.main.async {
                let failedPreparingVolume = self.preparingVolume
                self.preparingVolume = false
                self.busy = false; self.installCancellation = nil; self.downloadBar.isHidden = true
                switch result {
                case .success(let installed):self.saveSelection(installed); self.badge.stringValue = L("READY TO PLAY"); self.log(L("Installed. Click Play to start Firestorm.")); self.detail.stringValue = Self.coldStartHint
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
        let token = InstallCancellation()
        installCancellation = token
        busy = true
        downloadBar.isHidden = false
        downloadBar.doubleValue = 0
        badge.stringValue = L("DOWNLOADING GAME DATA")
        log(L("Preparing the full game data download from Firestorm…"))
        detail.stringValue = L("This optional download can be large. Keep World of Warcraft closed until it finishes, or pause to continue later.")
        updateButtons()
        let currentLocale = locale
        let backingVolume = managedDestination?.standardizedFileURL == selected.root.standardizedFileURL
            ? managedVolumeRecord?.imageURL.deletingLastPathComponent() : nil
        let managedRecord = managedVolumeRecord
        DispatchQueue.global(qos: .utility).async {
            let result = Result {
                try FullClientDownloader().download(in: selected, locale: currentLocale, cancellation: token, backingVolume: backingVolume) { item in
                    DispatchQueue.main.async {
                        guard self.installCancellation === token, !token.isCancelled else { return }
                        self.status.stringValue = item.message
                        self.downloadBar.doubleValue = item.fraction
                        let size = ByteCountFormatter.string(fromByteCount: item.completedBytes, countStyle: .file)
                        let total = ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file)
                        let speed = item.bytesPerSecond > 0 ? " · " + ByteCountFormatter.string(fromByteCount: Int64(item.bytesPerSecond), countStyle: .file) + L("/s") : ""
                        self.detail.stringValue = LF("%@ / %@%@ · Downloads resume if interrupted.", size, total, speed)
                    }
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
                    self.log(L("Full game data downloaded. Click Play to start Firestorm."))
                    self.detail.stringValue = L("The full game data for the selected language is installed. Future server updates may require more downloads.")
                case .failure(let error):
                    self.pausedFullDataRoot = selected.root
                    self.badge.stringValue = L("FULL DATA DOWNLOAD PAUSED")
                    let lostCurrentMount = managedMountLost && self.managedVolumeRecord == managedRecord
                    if lostCurrentMount { self.markManagedVolumeUnavailable() }
                    if token.isCancelled {
                        self.log(L("Full data download paused. Downloaded parts are saved."))
                    } else {
                        self.diagnostics.record(.fullDownload, error: error)
                        self.log(error.localizedDescription, error: true)
                    }
                    if !lostCurrentMount {
                        self.detail.stringValue = token.isCancelled
                            ? L("Click Resume full data download to continue. Keep the same game language to reuse downloaded parts.")
                            : L("Downloaded parts are saved. Use Logs or Copy diagnostics for details, then resume with the same game language.")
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
        pause.title = L("Pausing…")
        log(L("Pausing… Downloaded parts will be kept."))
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

    private func copyDiagnosticsReport(managedMountAvailable: Bool? = nil) {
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
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(report, forType: .string) {
            log(L("Diagnostics copied."))
        } else {
            log(L("Could not copy diagnostics."), error: true)
        }
    }
    @objc private func launch() {
        guard !busy, !updates.isPreparing, !launchNoticeVisible else { return }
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
        if let identity = coldStartNoticeIdentity(for:selected),
           !(UserDefaults.standard.stringArray(forKey:"AcknowledgedColdStartNotices") ?? []).contains(identity) {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = L("The first launch can take a while")
            alert.informativeText = L("When only the starter data from Firestorm is installed, World of Warcraft may need around 10 minutes to download and prepare more data before its window appears. Slower connections may take longer.\n\nThe WoW icon may keep bouncing in the Dock without showing a window during this time. Please keep the game open and wait.")
            alert.addButton(withTitle:L("Launch game"))
            alert.addButton(withTitle:L("Cancel"))
            launchNoticeVisible = true
            alert.beginSheetModal(for:window) { [weak self] response in
                guard let self else { return }
                self.launchNoticeVisible = false
                guard response == .alertFirstButtonReturn else { return }
                var seen = UserDefaults.standard.stringArray(forKey:"AcknowledgedColdStartNotices") ?? []
                if !seen.contains(identity) { seen.append(identity) }
                UserDefaults.standard.set(Array(seen.suffix(100)),forKey:"AcknowledgedColdStartNotices")
                self.prepareAndLaunch(selected)
            }
            return
        }
        prepareAndLaunch(selected)
    }
    /// The marker is present for starter installs and repaired older starter
    /// stores. Its creation date distinguishes a fresh reinstall at the same path.
    private func coldStartNoticeIdentity(for game:GameInstallation)->String? {
        let marker = game.root.appendingPathComponent("Data/data/.firestorm-index-format")
        guard let attributes = try? marker.resourceValues(forKeys:[.isRegularFileKey,.creationDateKey,.contentModificationDateKey]),
              attributes.isRegularFile == true else { return nil }
        let date = attributes.creationDate ?? attributes.contentModificationDate ?? Date(timeIntervalSince1970:0)
        return game.root.resolvingSymlinksInPath().standardizedFileURL.path + "|" + String(date.timeIntervalSince1970)
    }
    private func prepareAndLaunch(_ selected:GameInstallation) {
        let currentLocale = locale
        work(.prepareLaunch, { progress in try self.core.prepare(selected,locale:currentLocale,progress:progress); return L("Launching game…") },then:{self.openGame(selected)})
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
        if !busy { updateButtons() }
    }
    @objc private func openFolder() {
        if let target = pendingInstallDestination { NSWorkspace.shared.open(CleanInstaller.stagingDirectory(for:target)) }
        else if let selected { NSWorkspace.shared.open(selected.root) }
    }
    @objc private func openLogs() {
        if preparingVolume || (managedVolumeRecord != nil && selected == nil) {
            revealVolumeOperationLog()
            return
        }
        if let record = managedVolumeRecord {
            let expectedRoot = selected?.root
            DispatchQueue.global(qos: .utility).async {
                let mounted = Self.managedMountIsAvailable(record)
                DispatchQueue.main.async {
                    guard self.managedVolumeRecord == record, self.selected?.root == expectedRoot else { return }
                    if mounted { self.openAvailableLogs() }
                    else {
                        if !self.busy { self.markManagedVolumeUnavailable() }
                        self.revealVolumeOperationLog()
                    }
                }
            }
            return
        }
        openAvailableLogs()
    }

    private func revealVolumeOperationLog() {
        if !preparingVolume, let root = fullDownloadDiagnosticRoot {
            let fullDownloadLog = FullDownloadTrace.logURL(for: root)
            if FileManager.default.fileExists(atPath: fullDownloadLog.path) {
                NSWorkspace.shared.activateFileViewerSelecting([fullDownloadLog])
                return
            }
        }
        if FileManager.default.fileExists(atPath: volumeDiagnostics.logURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([volumeDiagnostics.logURL])
        } else {
            log(L("The volume operation log is not available yet. Use Copy diagnostics to share the current status."))
        }
    }

    private func openAvailableLogs() {
        if let target = pendingInstallDestination {
            let downloads = CleanInstaller.stagingDirectory(for:target).appendingPathComponent("downloads",isDirectory:true)
            let log = downloads.appendingPathComponent("download.log")
            if FileManager.default.fileExists(atPath:log.path) { NSWorkspace.shared.activateFileViewerSelecting([log]) }
            else if FileManager.default.fileExists(atPath:downloads.path) { NSWorkspace.shared.open(downloads) }
            else { self.log(L("No download log has been created yet.")) }
            return
        }
        guard let selected else { return }
        let persistentLog = FullDownloadTrace.logURL(for: selected.root)
        if FileManager.default.fileExists(atPath: persistentLog.path) {
            NSWorkspace.shared.activateFileViewerSelecting([persistentLog])
            return
        }
        let fullDownloadLog = selected.logs.appendingPathComponent("full-download.log")
        if FileManager.default.fileExists(atPath: fullDownloadLog.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fullDownloadLog])
        } else if FileManager.default.fileExists(atPath: selected.logs.path) {
            NSWorkspace.shared.open(selected.logs)
        } else if managedVolumeRecord != nil {
            revealVolumeOperationLog()
        } else {
            log(L("No download log has been created yet."))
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
        let c = NWConnection(host:"eu.mnight.fstorm.eu",port:1119,using:.tcp); connection = c
        var complete = false
        c.stateUpdateHandler = { state in
            DispatchQueue.main.async {
                guard !complete else { return }
                switch state {
                case .ready: complete = true; self.loginDiagnosticsStatus = .reachable; self.network.stringValue = L("●  Login endpoint reachable"); self.network.textColor = .systemGreen; c.cancel()
                case .failed: complete = true; self.loginDiagnosticsStatus = .unavailable; self.network.stringValue = L("●  Login endpoint unavailable"); self.network.textColor = muted; c.cancel()
                default:break
                }
            }
        }
        c.start(queue:DispatchQueue.global(qos:.utility))
        DispatchQueue.main.asyncAfter(deadline:.now()+6) {
            guard !complete else { return }; complete = true; c.cancel(); self.loginDiagnosticsStatus = .timedOut; self.network.stringValue = L("●  Login endpoint did not respond"); self.network.textColor = muted
        }
    }
}
