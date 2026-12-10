import Foundation

/// Only temporary directories and injected hdiutil responses are used here.
/// These checks never attach a real image or modify an external device.
enum APFSGameVolumeTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            guard try condition() else { throw LauncherFailure("APFS volume test failed: " + message) }
        }
        func rejection(_ message: String, _ operation: () throws -> Void) throws -> Error {
            do { try operation() }
            catch { checks += 1; return error }
            throw LauncherFailure("APFS volume test unexpectedly succeeded: " + message)
        }
        let files = FileManager.default
        let temporary = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("firestorm-volume-tests-\(UUID().uuidString)")
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }
        func fixture(_ name: String) throws -> Fixture { try Fixture(root: temporary.appendingPathComponent(name)) }

        let direct = try fixture("direct-apfs")
        direct.backingSupportsCloning = true
        let directResult = try direct.helper.prepareInstallation(at: direct.destination,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(directResult.destination.standardizedFileURL == direct.destination.standardizedFileURL,
                   "An APFS destination stays in the selected directory")
        try expect(directResult.record == nil && direct.commands.isEmpty,
                   "An APFS destination creates no managed image or hdiutil command")

        let created = try fixture("new-exfat")
        var announced: APFSGameVolume.Record?
        let prepared = try created.helper.prepareInstallation(at: created.destination,
            cancellation: InstallCancellation(), progress: { _ in }, recordCreated: { announced = $0 })
        guard let record = prepared.record else { throw LauncherFailure("Managed image record is missing") }
        try expect(announced?.identifier == record.identifier && announced?.imagePath == record.imagePath,
                   "The UI receives the persisted ownership identity and backing image path")
        try expect(record.imageURL.standardizedFileURL.deletingLastPathComponent() == created.backing.standardizedFileURL,
                   "The sparse image lives on the selected external backing volume")
        try expect(prepared.destination.standardizedFileURL.path.hasPrefix(created.mount.standardizedFileURL.path + "/"),
                   "The destination uses the actual attach mount point")
        try expect(prepared.destination.lastPathComponent == record.relativeGameFolder,
                   "The mounted destination matches the relative game folder in the record")
        let createCommands = created.commands.filter { $0.first == "create" }
        try expect(createCommands.count == 1, "The helper creates exactly one new image")
        let arguments = createCommands[0]
        try expect(arguments.contains("APFS") && arguments.contains("SPARSEBUNDLE") && arguments.contains("160g"),
                   "Creation requests an APFS sparse bundle with the planned virtual size")
        try expect(arguments.contains(record.imageURL.path) && !arguments.contains(where: { $0.hasPrefix("/dev/") }),
                   "Creation targets the new image file and never a physical disk")
        try expect(created.commands.allSatisfy { ["create", "info", "attach", "detach"].contains($0.first ?? "") },
                   "Managed image preparation invokes no formatting or disk-management command")
        try expect(files.fileExists(atPath: APFSGameVolume.ownershipURL(for: record.imageURL).path),
                   "The ownership sidecar survives image creation")

        let commandCount = created.commands.count
        let reused = try created.helper.remount(record, cancellation: InstallCancellation(), progress: { _ in })
        try expect(reused.destination == prepared.destination, "An already mounted owned image reuses its actual mount")
        let reuseCommands = Array(created.commands.dropFirst(commandCount))
        try expect(!reuseCommands.contains(where: { $0.first == "create" || $0.first == "attach" }),
                   "An already mounted owned image is neither recreated nor attached again")

        created.attached = false
        let beforeRemount = created.commands.count
        let remounted = try created.helper.remount(record, cancellation: InstallCancellation(), progress: { _ in })
        try expect(remounted.destination == prepared.destination, "An unmounted owned image can be mounted again")
        try expect(created.commands.dropFirst(beforeRemount).filter { $0.first == "attach" }.count == 1 &&
                   created.commands.filter { $0.first == "create" }.count == 1,
                   "Remount attaches the existing image without creating or replacing it")

        let foreign = try fixture("foreign-image")
        let foreignImage = foreign.destination.appendingPathExtension("sparsebundle")
        try files.createDirectory(at: foreignImage, withIntermediateDirectories: true)
        let sentinel = foreignImage.appendingPathComponent("foreign-data")
        try Data("do not replace".utf8).write(to: sentinel)
        _ = try rejection("foreign existing image") {
            _ = try foreign.helper.prepareInstallation(at: foreign.destination,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(try Data(contentsOf: sentinel) == Data("do not replace".utf8),
                   "A foreign image and its data remain unchanged")
        try expect(!foreign.commands.contains(where: { $0.first == "create" || $0.first == "attach" }),
                   "A foreign image is rejected before creation or mounting")

        let linked = try fixture("linked-image")
        let outside = linked.root.appendingPathComponent("foreign-package")
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: linked.destination.appendingPathExtension("sparsebundle"),
                                     withDestinationURL: outside)
        _ = try rejection("symlink image") {
            _ = try linked.helper.prepareInstallation(at: linked.destination,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(!linked.commands.contains(where: { $0.first == "create" || $0.first == "attach" }),
                   "A linked image is never created over or mounted")

        let linkedOwnership = try fixture("linked-ownership-record")
        let unrelatedMetadata = linkedOwnership.root.appendingPathComponent("unrelated-metadata")
        try Data("foreign metadata".utf8).write(to: unrelatedMetadata)
        let linkedImage = linkedOwnership.destination.appendingPathExtension("sparsebundle")
        try files.createSymbolicLink(at: APFSGameVolume.ownershipURL(for: linkedImage),
                                     withDestinationURL: unrelatedMetadata)
        _ = try rejection("symlink ownership sidecar") {
            _ = try linkedOwnership.helper.prepareInstallation(at: linkedOwnership.destination,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(try Data(contentsOf: unrelatedMetadata) == Data("foreign metadata".utf8),
                   "A linked ownership sidecar cannot overwrite unrelated metadata")

        let lowSpace = try fixture("low-space")
        lowSpace.freeBytes = 2_000_000_000
        _ = try rejection("insufficient physical backing space") {
            _ = try lowSpace.helper.prepareInstallation(at: lowSpace.destination,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(!lowSpace.commands.contains(where: { $0.first == "create" }),
                   "Insufficient physical space prevents image creation")

        let cancelled = try fixture("cancel-after-create")
        let token = InstallCancellation()
        cancelled.afterCreate = { token.cancel() }
        var cancelledRecord: APFSGameVolume.Record?
        _ = try rejection("pause after image record is persisted") {
            _ = try cancelled.helper.prepareInstallation(at: cancelled.destination, cancellation: token,
                progress: { _ in }, recordCreated: { value in cancelledRecord = value })
        }
        guard let saved = cancelledRecord else { throw LauncherFailure("Cancellation lost the managed image record") }
        try expect(files.fileExists(atPath: saved.imageURL.path) &&
                   files.fileExists(atPath: APFSGameVolume.ownershipURL(for: saved.imageURL).path),
                   "Cancellation preserves the created image and its ownership record")
        try expect(cancelled.commands.filter { $0.first == "create" }.count == 1,
                   "Cancellation creates at most the one owned image")

        let beforeCreation = try fixture("cancel-before-create")
        let beforeToken = InstallCancellation()
        var pending: APFSGameVolume.Record?
        _ = try rejection("pause at the persisted ownership reservation") {
            _ = try beforeCreation.helper.prepareInstallation(at: beforeCreation.destination, cancellation: beforeToken,
                progress: { _ in }, recordCreated: { value in pending = value; beforeToken.cancel() })
        }
        guard let pendingRecord = pending else { throw LauncherFailure("Pre-create cancellation lost the ownership record") }
        try expect(!files.fileExists(atPath: pendingRecord.imageURL.path) && beforeCreation.commands.isEmpty,
                   "Cancellation at the reservation checkpoint starts no image creation")
        let pendingRecovery = try beforeCreation.helper.remount(pendingRecord,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(pendingRecovery.record?.identifier == pendingRecord.identifier &&
                   beforeCreation.commands.filter { $0.first == "create" }.count == 1,
                   "The persisted pending reservation can create its image after restart")

        let failedCreation = try fixture("failed-before-image-exists")
        failedCreation.createFailuresRemaining = 1
        var planned: APFSGameVolume.Record?
        _ = try rejection("hdiutil creation failure before an image exists") {
            _ = try failedCreation.helper.prepareInstallation(at: failedCreation.destination,
                cancellation: InstallCancellation(), progress: { _ in }, recordCreated: { planned = $0 })
        }
        guard let reservation = planned else { throw LauncherFailure("Creation failure lost the ownership reservation") }
        try expect(!files.fileExists(atPath: reservation.imageURL.path) &&
                   files.fileExists(atPath: APFSGameVolume.ownershipURL(for: reservation.imageURL).path),
                   "A failed new image preserves its ownership reservation without inventing image data")
        let recovered = try failedCreation.helper.remount(reservation,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(recovered.record?.identifier == reservation.identifier && files.fileExists(atPath: reservation.imageURL.path),
                   "Remount safely retries the same owned pending creation after restart")
        try expect(failedCreation.commands.filter { $0.first == "create" }.count == 2,
                   "Pending recovery makes exactly one new creation attempt")

        let deleted = try fixture("completed-image-deleted")
        let prior = try deleted.helper.prepareInstallation(at: deleted.destination,
            cancellation: InstallCancellation(), progress: { _ in })
        guard let completedRecord = prior.record else { throw LauncherFailure("Completed image record is missing") }
        try files.removeItem(at: completedRecord.imageURL)
        deleted.attached = false
        _ = try rejection("completed image data is missing") {
            _ = try deleted.helper.remount(completedRecord,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(!files.fileExists(atPath: completedRecord.imageURL.path) &&
                   deleted.commands.filter { $0.first == "create" }.count == 1,
                   "A missing completed image is never silently recreated as an empty installation")
        try expect(files.fileExists(atPath: APFSGameVolume.ownershipURL(for: completedRecord.imageURL).path),
                   "The record for missing completed image data remains available for recovery")

        let wrongUUID = try fixture("wrong-mounted-uuid")
        let uuidPrepared = try wrongUUID.helper.prepareInstallation(at: wrongUUID.destination,
            cancellation: InstallCancellation(), progress: { _ in })
        guard let uuidRecord = uuidPrepared.record else { throw LauncherFailure("UUID test record is missing") }
        wrongUUID.mountedUUID = "33333333-3333-3333-3333-333333333333"
        _ = try rejection("mounted volume UUID differs from the saved record") {
            _ = try wrongUUID.helper.remount(uuidRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(wrongUUID.commands.filter { $0.first == "create" }.count == 1,
                   "A volume identity mismatch never recreates the backing image")

        let wrongMarker = try fixture("wrong-mounted-marker")
        let markerPrepared = try wrongMarker.helper.prepareInstallation(at: wrongMarker.destination,
            cancellation: InstallCancellation(), progress: { _ in })
        guard let markerRecord = markerPrepared.record else { throw LauncherFailure("Marker test record is missing") }
        let markerURL = wrongMarker.mount.appendingPathComponent(APFSGameVolume.markerName)
        var marker = try JSONSerialization.jsonObject(with: Data(contentsOf: markerURL)) as! [String: Any]
        marker["identifier"] = UUID().uuidString
        let changedMarker = try JSONSerialization.data(withJSONObject: marker)
        try changedMarker.write(to: markerURL)
        _ = try rejection("mounted ownership marker belongs to another image") {
            _ = try wrongMarker.helper.remount(markerRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(try Data(contentsOf: markerURL) == changedMarker,
                   "A mismatched mounted ownership marker is never overwritten")

        let missing = try fixture("disconnected-drive")
        let mounted = try missing.helper.prepareInstallation(at: missing.destination,
            cancellation: InstallCancellation(), progress: { _ in })
        guard let missingRecord = mounted.record else { throw LauncherFailure("Image record is missing") }
        let serialized = try JSONEncoder().encode(missingRecord)
        let disconnected = missing.root.appendingPathComponent("temporarily-disconnected-backing")
        try files.moveItem(at: missing.backing, to: disconnected)
        missing.backingIsConnected = false
        missing.attached = false
        let beforeMissing = missing.commands.count
        let error = try rejection("disconnected backing drive") {
            _ = try missing.helper.remount(missingRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(error is LauncherFailure, "A missing external drive produces a user-facing error")
        let preservedOwnership = disconnected.appendingPathComponent(
            APFSGameVolume.ownershipURL(for: missingRecord.imageURL).lastPathComponent)
        let preservedRecord = try JSONDecoder().decode(APFSGameVolume.Record.self, from: Data(contentsOf: preservedOwnership))
        try expect(preservedRecord == JSONDecoder().decode(APFSGameVolume.Record.self, from: serialized),
                   "A missing drive preserves the saved reconnect record")
        try expect(!missing.commands.dropFirst(beforeMissing).contains(where: { $0.first == "create" || $0.first == "attach" }),
                   "A disconnected image is never recreated on another volume")

        let malformed = try fixture("malformed-attach")
        malformed.attachOutput = Data("not a property list".utf8)
        _ = try rejection("invalid attach output") {
            _ = try malformed.helper.prepareInstallation(at: malformed.destination,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(malformed.commands.filter { $0.first == "create" }.count == 1,
                   "An attach parsing failure never retries creation over the image")

        let ambiguous = try fixture("ambiguous-attach")
        let secondMount = ambiguous.root.appendingPathComponent("other-mounted-volume")
        try files.createDirectory(at: secondMount, withIntermediateDirectories: true)
        ambiguous.additionalMounts = [secondMount]
        _ = try rejection("ambiguous attach mount points") {
            _ = try ambiguous.helper.prepareInstallation(at: ambiguous.destination,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(ambiguous.commands.filter { $0.first == "create" }.count == 1,
                   "Ambiguous attachment does not overwrite the image")
        for (index, invalidPath) in ["relative-mounted-volume", "", "/"].enumerated() {
            let invalid = try fixture("invalid-mount-path-\(index)")
            invalid.attachOutput = try PropertyListSerialization.data(fromPropertyList:
                ["system-entities": [["mount-point": invalidPath]]], format: .xml, options: 0)
            _ = try rejection("non-absolute or empty attach mount point") {
                _ = try invalid.helper.prepareInstallation(at: invalid.destination,
                    cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(invalid.commands.filter { $0.first == "create" }.count == 1,
                       "An invalid mount result preserves the one created image for recovery")
        }
        return checks
    }

    private final class Fixture {
        let root: URL
        let backing: URL
        let mount: URL
        var destination: URL { backing.appendingPathComponent("Firestorm Midnight", isDirectory: true) }
        var commands = [[String]]()
        var attached = false
        var backingSupportsCloning = false
        var backingIsConnected = true
        var mountedUUID = "22222222-2222-2222-2222-222222222222"
        var freeBytes: Int64? = 166 * 1024 * 1024 * 1024
        var attachOutput: Data?
        var afterCreate: (() -> Void)?
        var createFailuresRemaining = 0
        var additionalMounts = [URL]()
        var image: URL?
        var helper: APFSGameVolume {
            APFSGameVolume(runner: { [unowned self] in try command($0) },
                inspectVolume: { [unowned self] url in
                    if url.standardizedFileURL.path.hasPrefix(backing.standardizedFileURL.path) {
                        guard backingIsConnected else { throw NSError(domain: NSPOSIXErrorDomain, code: 2) }
                        return .init(fileSystem: backingSupportsCloning ? "apfs" : "exfat",
                                     supportsCloning: backingSupportsCloning,
                                     uuid: "11111111-1111-1111-1111-111111111111")
                    }
                    guard url.standardizedFileURL == mount.standardizedFileURL ||
                          additionalMounts.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) else {
                        throw LauncherFailure("The injected volume validator refused an unrelated path")
                    }
                    if !attached {
                        return .init(fileSystem: "exfat", supportsCloning: false, uuid: nil)
                    }
                    return .init(fileSystem: "apfs", supportsCloning: true,
                                 uuid: mountedUUID)
                }, availableBytes: { [unowned self] _ in freeBytes })
        }
        init(root: URL) throws {
            self.root = root
            backing = root.appendingPathComponent("external-backing", isDirectory: true)
            mount = root.appendingPathComponent("actual-mounted-volume-2", isDirectory: true)
            try FileManager.default.createDirectory(at: backing, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        }
        private func plist(_ object: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
        }
        private func entities() -> [[String: Any]] {
            [["dev-entry": "/dev/test-virtual-disk", "content-hint": "GUID_partition_scheme"]] +
                ([mount] + additionalMounts).map { ["mount-point": $0.path, "volume-kind": "apfs",
                    "content-hint": "Apple_APFS", "dev-entry": "/dev/test-virtual-volume"] }
        }
        private func command(_ arguments: [String]) throws -> APFSGameVolume.CommandResult {
            commands.append(arguments)
            switch arguments.first {
            case "create":
                if createFailuresRemaining > 0 {
                    createFailuresRemaining -= 1
                    return .init(status: 1, output: Data(), error: "Injected image creation failure")
                }
                guard let path = arguments.last, path.hasSuffix(".sparsebundle"), !path.hasPrefix("/dev/") else {
                    throw LauncherFailure("The injected runner refused a non-image creation target")
                }
                let image = URL(fileURLWithPath: path, isDirectory: true)
                guard !FileManager.default.fileExists(atPath: image.path) else {
                    throw LauncherFailure("The injected runner refused to overwrite an image")
                }
                try FileManager.default.createDirectory(at: image, withIntermediateDirectories: false)
                try plist(["diskimage-bundle-type": "com.apple.diskimage.sparsebundle"])
                    .write(to: image.appendingPathComponent("Info.plist"))
                self.image = image
                afterCreate?()
                return .init(status: 0, output: Data(), error: "")
            case "info":
                let images: [[String: Any]] = attached && image != nil
                    ? [["image-path": image!.path, "system-entities": entities()]] : []
                return .init(status: 0, output: try plist(["images": images]), error: "")
            case "attach":
                attached = true
                return .init(status: 0, output: try attachOutput ?? plist(["system-entities": entities()]), error: "")
            case "detach":
                attached = false
                return .init(status: 0, output: Data(), error: "")
            default: throw LauncherFailure("The injected runner refused an unexpected hdiutil operation")
            }
        }
    }
}
