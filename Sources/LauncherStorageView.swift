import AppKit

/// A compact, read-only details panel. The presenting controller owns the sheet.
@MainActor
final class LauncherStorageView: NSView {
    static let preferredSize = NSSize(width: 640, height: 570)
    var onClose: (() -> Void)?
    private let root: URL?
    private let record: APFSGameVolume.Record?
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let scanStatus = NSTextField(wrappingLabelWithString: "")
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let refresh = NSButton()
    private let cancel = NSButton()
    private let done = NSButton()
    private var fields: [Field: NSTextField] = [:]
    private var rows: [Field: NSView] = [:]
    private var token: LauncherStorage.Cancellation?
    private var generation = UUID()
    private var started = false
    private var snapshot: LauncherStorage.Snapshot?

    private enum Field: CaseIterable {
        case client, backups, image, gameFree, backingFree
        var key: String {
            switch self {
            case .client: return "Client files"
            case .backups: return "Add-on backups (included in client)"
            case .image: return "APFS image files on backing drive"
            case .gameFree: return "Free space on game volume"
            case .backingFree: return "Free space on backing drive"
            }
        }
    }

    init(root: URL?, record: APFSGameVolume.Record?) {
        self.root = root; self.record = record
        super.init(frame: NSRect(origin: .zero, size: Self.preferredSize))
        build()
        refreshLocalization()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { token?.cancel() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !started { start() }
        else if window == nil { token?.cancel() }
    }

    func start() {
        started = true
        rescan()
    }

    func refreshLocalization() {
        title.stringValue = L("Storage details")
        subtitle.stringValue = root?.path ?? record?.imageURL.path ?? L("No client selected.")
        refresh.title = L("Refresh")
        cancel.title = L("Cancel scan")
        done.title = L("Done")
        for (field, row) in rows {
            (row.subviews.first as? NSStackView)?.arrangedSubviews.first.flatMap { $0 as? NSTextField }?.stringValue = L(field.key)
        }
        notice.stringValue = L("Allocated file bytes may count shared APFS clone blocks more than once and are not exclusive disk usage. Backups are included in the client total. The APFS image contains the client; do not add these totals together. Free space excludes the purgeable-space estimate.")
        if let snapshot { render(snapshot) }
        else if token == nil {
            fields.values.forEach { $0.stringValue = L("Unavailable") }
        }
    }

    private func build() {
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.isSelectable = true
        subtitle.maximumNumberOfLines = 3
        scanStatus.font = .systemFont(ofSize: 11)
        scanStatus.maximumNumberOfLines = 3
        notice.font = .systemFont(ofSize: 11)
        notice.textColor = .secondaryLabelColor
        spinner.style = .spinning
        spinner.controlSize = .small
        let statusRow = NSStackView(views: [spinner, scanStatus])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 8
        let body = NSStackView(views: [title, subtitle, statusRow])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 15
        for field in Field.allCases {
            let heading = NSTextField(wrappingLabelWithString: "")
            heading.font = .systemFont(ofSize: 12, weight: .medium)
            heading.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            let value = NSTextField(wrappingLabelWithString: "")
            value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            value.isSelectable = true
            value.maximumNumberOfLines = 4
            let contents = NSStackView(views: [heading, value])
            contents.orientation = .horizontal
            contents.alignment = .top
            contents.spacing = 20
            let row = NSView()
            row.addSubview(contents)
            contents.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                contents.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                contents.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                contents.topAnchor.constraint(equalTo: row.topAnchor),
                contents.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                heading.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.43),
            ])
            body.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
            fields[field] = value
            rows[field] = row
            if record == nil && (field == .image || field == .backingFree) { row.isHidden = true }
        }
        body.addArrangedSubview(notice)
        let document = StorageScrollDocument()
        document.addSubview(body)
        body.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        addSubview(scroll)
        let spacer = NSView()
        let buttons = NSStackView(views: [refresh, cancel, spacer, done])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 9
        for button in [refresh, cancel, done] { button.bezelStyle = .rounded; button.target = self }
        refresh.action = #selector(rescan)
        cancel.action = #selector(stopScan)
        done.action = #selector(closePanel)
        done.keyEquivalent = "\r"
        addSubview(buttons)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 22),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -18),
            buttons.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            buttons.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            body.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            body.topAnchor.constraint(equalTo: document.topAnchor),
            body.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            subtitle.widthAnchor.constraint(equalTo: body.widthAnchor),
            statusRow.widthAnchor.constraint(equalTo: body.widthAnchor),
            notice.widthAnchor.constraint(equalTo: body.widthAnchor),
        ])
        cancel.isHidden = true
    }

    @objc private func rescan() {
        token?.cancel()
        generation = UUID()
        let request = generation
        let token = LauncherStorage.Cancellation()
        self.token = token
        snapshot = nil
        fields.values.forEach { $0.stringValue = L("Calculating…") }
        scanStatus.stringValue = L("Reading file sizes…")
        scanStatus.textColor = .secondaryLabelColor
        refresh.isEnabled = false
        cancel.isHidden = false
        cancel.isEnabled = true
        spinner.startAnimation(nil)
        LauncherStorage.inspectAsync(root: root, record: record, cancellation: token, progress: { [weak self] progress in
            DispatchQueue.main.async {
                guard let self, self.generation == request else { return }
                self.scanStatus.stringValue = LF("Examined %@ entries…", String(progress.entriesScanned))
            }
        }) { [weak self] result in
            guard let self, self.generation == request else { return }
            self.token = nil
            self.refresh.isEnabled = true
            self.cancel.isHidden = true
            self.spinner.stopAnimation(nil)
            switch result {
            case .success(let snapshot): self.snapshot = snapshot; self.render(snapshot)
            case .failure(let error) where error is CancellationError:
                self.fields.values.forEach { $0.stringValue = L("Unavailable") }
                self.scanStatus.stringValue = L("Scan cancelled.")
            case .failure:
                self.fields.values.forEach { $0.stringValue = L("Unavailable") }
                self.scanStatus.textColor = .systemRed
                self.scanStatus.stringValue = L("Storage information could not be read. Reconnect the drive and refresh.")
            }
        }
    }

    @objc private func stopScan() {
        token?.cancel()
        cancel.isEnabled = false
        scanStatus.stringValue = L("Cancelling scan…")
    }
    @objc private func closePanel() { token?.cancel(); generation = UUID(); onClose?() }

    private func render(_ snapshot: LauncherStorage.Snapshot) {
        fields[.client]?.stringValue = usage(snapshot.client)
        fields[.backups]?.stringValue = usage(snapshot.addonBackups)
        fields[.image]?.stringValue = bytes(snapshot.image?.allocatedBytes, complete: snapshot.image?.isComplete ?? false)
        fields[.gameFree]?.stringValue = bytes(snapshot.gameVolumeAvailableBytes)
        fields[.backingFree]?.stringValue = bytes(snapshot.backingVolumeAvailableBytes)
        scanStatus.textColor = .secondaryLabelColor
        if snapshot.issues.contains(.limitReached) {
            scanStatus.stringValue = L("The scan reached its time or entry limit. Partial sizes are lower bounds; refresh to try again.")
        } else if snapshot.issues.contains(.unreadableEntries) || snapshot.issues.contains(.overflow) {
            scanStatus.stringValue = L("Some files could not be measured. Partial sizes are lower bounds.")
        } else if snapshot.issues.contains(.skippedLinks) || snapshot.issues.contains(.skippedMountedVolumes) {
            scanStatus.stringValue = L("Links and other mounted volumes are excluded. Partial sizes are lower bounds.")
        } else if snapshot.issues.contains(.clientUnavailable) || snapshot.issues.contains(.imageUnavailable) {
            scanStatus.stringValue = L("Some storage is unavailable. Reconnect the drive and refresh.")
        } else if root == nil && record == nil {
            scanStatus.stringValue = L("Choose a client to see its storage usage.")
        } else { scanStatus.stringValue = LF("Examined %@ entries.", String(snapshot.entriesScanned)) }
    }

    private func usage(_ value: LauncherStorage.Usage?) -> String {
        guard let value else { return L("Unavailable") }
        return LF("Logical: %@\nAllocated file bytes: %@", bytes(value.logicalBytes, complete: value.isComplete),
                  bytes(value.allocatedBytes, complete: value.isComplete))
    }
    private func bytes(_ value: Int64?, complete: Bool = true) -> String {
        guard let value else { return L("Unavailable") }
        let text = ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
        return complete ? text : LF("At least %@", text)
    }
}

private final class StorageScrollDocument: NSView {
    override var isFlipped: Bool { true }
}
