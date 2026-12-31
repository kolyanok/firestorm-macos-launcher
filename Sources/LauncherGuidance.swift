import Foundation
import CryptoKit

/// Small, read-only state used by startup guidance. Completion means that the
/// preload transaction wrote its marker for this exact build and game locale;
/// it is not a promise that every future game asset is already on disk.
enum LauncherGuidance {
    struct InstallationState: Equatable {
        let identity: String
        let fullDataInstalled: Bool
        let isAvailable: Bool
        let isSupportedLocale: Bool
        var updateAvailable = false
        var fullDownloadPending = false
    }

    struct OfferContext {
        var busy = false
        var gameIsRunning = false
        var installationPending = false
        var volumeAvailable = true
        var hasAttachedSheet = false
        var windowIsVisible = true
    }

    private struct Completion: Decodable {
        let build: String
        let locale: String
    }

    /// Reads directory attributes, bounded .fsbuild and completion metadata. No
    /// world archives are enumerated, read, verified or modified here.
    static func inspect(root: URL, locale: String, build: String = CleanInstaller.build) -> InstallationState {
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        let files = FileManager.default
        let rootAttributes = try? files.attributesOfItem(atPath: canonical.path)
        let dataRoot = canonical.appendingPathComponent("Data", isDirectory: true)
        let dataAttributes = try? files.attributesOfItem(atPath: dataRoot.path)
        let available = canonical.isFileURL &&
            rootAttributes?[.type] as? FileAttributeType == .typeDirectory &&
            dataAttributes?[.type] as? FileAttributeType == .typeDirectory
        let supported = ["ruRU", "enUS", "enGB", "deDE", "frFR", "esES"].contains(locale)

        let metadata = canonical.appendingPathComponent(".fsbuild")
        var revision: GameDataRevision?
        if available, let attrs = try? files.attributesOfItem(atPath: metadata.path),
           attrs[.type] as? FileAttributeType == .typeRegular,
           let bytes = try? GameInstallation.boundedRead(metadata), let text = String(data: bytes, encoding: .utf8) {
            revision = GameDataRevision.detect(in: text)
        }
        let activeBuild = revision?.build ?? build
        let partial = available && GameDataUpdate.hasPartialFullDownload(in: canonical)

        // Path alone would suppress a new installation created at the same
        // destination. The root inode and creation date survive ordinary file
        // changes and APFS remounts, but distinguish a replacement directory.
        // Do not use the filesystem device number: it can change on remount.
        let inode = (rootAttributes?[.systemFileNumber] as? NSNumber)?.stringValue ?? "missing"
        let creation = (rootAttributes?[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let identityParts = [canonical.path, inode, String(creation), activeBuild, locale]
        let encoded = (try? JSONEncoder().encode(identityParts)) ?? Data()
        let identity = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()

        let marker = dataRoot.appendingPathComponent(".firestorm-full-data.json")
        let completion = available ? readCompletion(at: marker) : nil
        let full = supported && completion?.build == activeBuild && completion?.locale == locale
        return InstallationState(identity: identity, fullDataInstalled: full,
                                 isAvailable: available, isSupportedLocale: supported,
                                 updateAvailable: revision == .previous && !partial, fullDownloadPending: partial)
    }

    private static func ready(_ state: InstallationState, _ context: OfferContext) -> Bool {
        state.isAvailable && state.isSupportedLocale && context.volumeAvailable && context.windowIsVisible &&
            !context.busy && !context.gameIsRunning && !context.installationPending && !context.hasAttachedSheet
    }

    static func shouldOfferUpdate(_ state: InstallationState, context: OfferContext, offeredThisSession: Set<String>) -> Bool {
        state.updateAvailable && ready(state, context) && !offeredThisSession.contains(state.identity)
    }

    /// The caller owns persistence and UI. Put "Later" identities in a session
    /// set; put explicitly suppressed identities in saved preferences. This
    /// prevents startup, verification and Play from opening repeated sheets.
    static func shouldOfferFullData(_ state: InstallationState?, context: OfferContext,
                                    suppressed: Set<String> = [], offeredThisSession: Set<String> = []) -> Bool {
        guard let state, ready(state, context), !state.fullDataInstalled, !state.updateAvailable,
              !state.fullDownloadPending,
              !suppressed.contains(state.identity), !offeredThisSession.contains(state.identity) else { return false }
        return true
    }

    private static func readCompletion(at url: URL) -> Completion? {
        let maximumBytes = 4096
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size > 0, size <= maximumBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: maximumBytes + 1),
              !bytes.isEmpty, bytes.count <= maximumBytes else { return nil }
        return try? JSONDecoder().decode(Completion.self, from: bytes)
    }
}
