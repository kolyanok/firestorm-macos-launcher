import AppKit

/// Short, task-oriented guidance. This view does not read accounts, change game
/// files or start downloads; the controller owns troubleshooting actions.
@MainActor
final class LauncherHelpView: NSView {
    var openLogs: (() -> Void)?
    var copyDiagnostics: (() -> Void)?
    var reportIssue: (() -> Void)?
    private var content: NSStackView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        refreshLocalization()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refreshLocalization() {
        content?.removeFromSuperview()

        let title = text(L("A little help before you play"), size: 22, weight: .semibold)
        let subtitle = body(L("The essentials for installing, signing in and getting back into the game."))
        let heading = vertical([title, subtitle], spacing: 7)

        let start = section(
            title: L("Start here"), symbol: "play.circle",
            description: L("For a new installation, choose the game language and click Install. Already have the game? Use Locate game… and choose the folder containing Data and _midnight_.")
        )

        let accountLinks = NSStackView(views: [
            link(L("Create account ↗"), action: #selector(createAccount)),
            link(L("Reset password ↗"), action: #selector(resetPassword)),
        ])
        accountLinks.orientation = .horizontal
        accountLinks.alignment = .centerY
        accountLinks.spacing = 14
        let signIn = section(
            title: L("Sign in to the game"), symbol: "key",
            description: L("Type your password manually in the WoW sign-in window. Pasted passwords can be read incorrectly and may cause a disconnect. Enter your password only in the game, never in this launcher."),
            extra: accountLinks
        )

        let downloads = section(
            title: L("Download now or stream while playing"), symbol: "arrow.down.circle",
            description: L("The starter download is about 297 MB. On the first launch, the WoW icon may bounce in the Dock for several minutes while more data is prepared. Leave it open and wait.\n\nDownload full game data preloads about 130 GB and needs about 132 GB of additional free space. It reduces background streaming; some small assets may still download while playing. You can pause and resume with the same game language.")
        )

        let drive = section(
            title: L("Using an external drive"), symbol: "externaldrive",
            description: L("Keep the drive connected while WoW or a download is running. Before unplugging it, close WoW, pause downloads and eject the drive in Finder. After reconnecting, use Retry volume or Resume to continue with the saved files.")
        )

        let troubleshooting = NSStackView(views: [
            action(L("Logs"), selector: #selector(showLogs)),
            action(L("Copy diagnostics"), selector: #selector(copyReport)),
            action(L("Report a problem ↗"), selector: #selector(reportProblem)),
        ])
        troubleshooting.orientation = .horizontal
        troubleshooting.alignment = .centerY
        troubleshooting.spacing = 8
        let repair = section(
            title: L("Something not working?"), symbol: "wrench.and.screwdriver",
            description: L("Open Manage… to find Verify and Repair client. If the problem continues, open Logs or copy diagnostics and include them when reporting the issue."),
            extra: troubleshooting
        )

        let stack = vertical([heading, start, signIn, downloads, drive, repair], spacing: 14)
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitle.widthAnchor.constraint(equalTo: heading.widthAnchor),
        ])
        for card in [start, signIn, downloads, drive, repair] {
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        content = stack
    }

    private func section(title: String, symbol: String, description: String, extra: NSView? = nil) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.106, blue: 0.14, alpha: 1).cgColor
        card.layer?.cornerRadius = 10

        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)
        let heading = text(title, size: 13, weight: .semibold)
        let header = NSStackView(views: [icon, heading])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        let description = body(description)
        let stack = vertical([header, description] + (extra.map { [$0] } ?? []), spacing: 10)
        card.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 15),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -15),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            description.widthAnchor.constraint(equalTo: stack.widthAnchor),
            icon.widthAnchor.constraint(equalToConstant: 17),
            icon.heightAnchor.constraint(equalToConstant: 17),
        ])
        return card
    }

    private func vertical(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private func text(_ value: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: value)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }

    private func body(_ value: String) -> NSTextField {
        let label = text(value, size: 12, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.isSelectable = true
        return label
    }

    private func action(_ title: String, selector: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: selector)
        button.bezelStyle = .rounded
        return button
    }

    private func link(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.isBordered = false
        button.font = .systemFont(ofSize: 12, weight: .medium)
        button.contentTintColor = NSColor(calibratedRed: 1, green: 0.66, blue: 0.27, alpha: 1)
        button.alignment = .left
        return button
    }

    private func openAccountPage(_ route: String) {
        let language = LauncherLocalization.language == "ru" ? "ru" : "en"
        if let url = URL(string: "https://firestorm-servers.com/\(language)/welcome/\(route)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func createAccount() { openAccountPage("register") }
    @objc private func resetPassword() { openAccountPage("password_forgotten") }
    @objc private func showLogs() { openLogs?() }
    @objc private func copyReport() { copyDiagnostics?() }
    @objc private func reportProblem() { reportIssue?() }
}
