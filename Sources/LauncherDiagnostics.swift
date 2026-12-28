import Foundation

struct LauncherDiagnostics {
    /// Session logs belong to this client even when a previous download has a persistent log.
    static func gameLogFolder(for game: GameInstallation) -> URL? {
        let folder = game.logs
        guard (try? LauncherCore.ensureMutablePath(folder, root: game.root)) != nil,
              let attributes = try? FileManager.default.attributesOfItem(atPath: folder.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
        return folder
    }

    enum RealmStatus: String {
        case notLoaded = "Not checked"
        case checking = "Checking"
        case online = "Online"
        case restricted = "Online (restricted)"
        case offline = "Offline"
        case unavailable = "Unavailable"
    }

    enum LoginStatus: String {
        case checking = "Checking"
        case reachable = "Reachable"
        case unavailable = "Unavailable"
        case timedOut = "Timed out"
    }

    enum Operation: String {
        case install = "Install game"
        case fullDownload = "Download full game data"
        case mountVolume = "Prepare APFS game volume"
        case selectClient = "Select client"
        case verify = "Verify client"
        case repair = "Repair client"
        case clone = "Create separate client"
        case restore = "Restore client backup"
        case prepareLaunch = "Prepare game launch"
        case gameLaunch = "Start game process"
        case gameExit = "Game exited with code"
        case resetCache = "Reset game cache"
        case removeClient = "Remove client"
        case installAddon = "Install add-on"
        case updateAddon = "Update add-on"
        case restoreAddon = "Restore add-on backup"
        case transferClient = "Move game client"
        case exportDiagnostics = "Export diagnostics"
        case removeAddon = "Remove add-on"
    }

    private static let issueLimit = 5
    private static let safeLauncherFailureMessages = [
        "The game executable is missing or cannot be launched.",
        "No macOS World of Warcraft client was found in _midnight_.",
        "Game data Data/data/data.000 is missing. Choose a complete client.",
        "Could not create the game launch log.",
        "The bundled client archive Client.zip is missing.",
        "The bundled client version does not match the supported version.",
        "Another launcher is already using this installation.",
        "Close all running copies of World of Warcraft first.",
        "At least 3 GB of free space is needed for the starter installation. The game will need more space as world assets stream in.",
    ]
    private var recentIssues: [String] = []

    /// Report fixed launcher messages or known domains and numeric codes. Never
    /// include unrestricted error messages, userInfo, or game log contents.
    mutating func record(_ operation: Operation, error: Error) {
        if let failure = error as? APFSGameVolume.CommandFailure {
            appendIssue("\(operation.rawValue) failed (hdiutil \(APFSVolumeDiagnostics.safeStage(failure.stage)) \(failure.code))")
            return
        }
        if let failure = error as? LauncherFailure,
           let message = Self.safeLauncherFailureMessages.first(where: {
               $0 == failure.message || LauncherLocalization.text($0, language: "ru") == failure.message
           }) {
            appendIssue("\(operation.rawValue) failed. \(message)")
            return
        }
        let chain = Self.safeErrorChain(error)
        guard !chain.isEmpty else {
            appendIssue("\(operation.rawValue) failed")
            return
        }
        appendIssue("\(operation.rawValue) failed (\(chain.joined(separator: " → ")))")
    }

    mutating func record(_ operation: Operation, code: Int) {
        appendIssue("\(operation.rawValue) \(code)")
    }

    func report(launcherVersion: String, gameVersion: String?, realmStatus: RealmStatus, loginStatus: LoginStatus,
                launcherBuild: String? = nil) -> String {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        var lines = [
            "Firestorm Launcher diagnostics",
            "Launcher version: \(Self.safeVersion(launcherVersion))",
            "macOS version: \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
            "Launcher architecture: \(Self.architecture)",
            "Game build: \(gameVersion.map(Self.safeVersion) ?? "No client selected")",
            "Supported game build: \(GameInstallation.supportedVersion)",
            "Silvermoon realm: \(realmStatus.rawValue)",
            "Login endpoint: \(loginStatus.rawValue)",
            "Login region preference: \(FirestormRouting.shared.portal.rawValue.uppercased())",
            "Streaming preference: \(FirestormRouting.shared.streamingSource.rawValue)",
            "Full download preference: \(FirestormRouting.shared.source.rawValue)",
            "Recent launcher errors (this session):",
        ]
        if let launcherBuild, !launcherBuild.isEmpty, launcherBuild.utf8.count <= 12,
           launcherBuild.utf8.allSatisfy({ (48...57).contains($0) }) {
            lines.insert("Launcher build: \(launcherBuild)", at: 2)
        }
        let issues = recentIssues.isEmpty ? ["None recorded"] : recentIssues.reversed().map { "- \($0)" }
        return (lines + issues).joined(separator: "\n")
    }

    /// Error descriptions and userInfo can contain paths or credentials.
    /// Preserve only known domain names and numeric codes, with a fixed depth.
    static func safeErrorChain(_ error: Error) -> [String] {
        var current: NSError? = error as NSError
        var seen = Set<ObjectIdentifier>()
        var values: [String] = []
        var depth = 0
        while let value = current, depth < 4 {
            depth += 1
            guard seen.insert(ObjectIdentifier(value)).inserted else { break }
            let domain: String
            switch value.domain {
            case NSCocoaErrorDomain: domain = "Cocoa"
            case NSPOSIXErrorDomain: domain = "POSIX"
            case NSURLErrorDomain: domain = "URL"
            default: domain = "Launcher"
            }
            // Keep legacy behavior for an unknown top-level Swift error, but
            // retain a known underlying system cause when one is present.
            if domain != "Launcher" { values.append("\(domain) \(value.code)") }
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
            if current == nil { break }
        }
        return values
    }

    private mutating func appendIssue(_ issue: String) {
        if recentIssues.count == Self.issueLimit { recentIssues.removeFirst() }
        recentIssues.append(issue)
    }

    private static func safeVersion(_ version: String) -> String {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(components.count), components.allSatisfy({ part in
            (1...8).contains(part.utf8.count) && part.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return "Unknown" }
        return version
    }

    private static var architecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "Unknown"
        #endif
    }
}
