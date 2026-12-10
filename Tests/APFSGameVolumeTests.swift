import Foundation
import Darwin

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

        created.mounted = false
        let beforeMountVolume = created.commands.count
        let recoveredMount = try created.helper.remount(record,
            cancellation: InstallCancellation(), progress: { _ in })
        let recoveryCommands = Array(created.commands.dropFirst(beforeMountVolume))
        try expect(recoveredMount.destination == prepared.destination && recoveredMount.record?.volumeUUID == record.volumeUUID,
                   "An attached but unmounted image recovers its actual mounted game folder and saved volume identity")
        try expect(recoveryCommands.contains(["mountvol", Fixture.leaf, "-plist", "-timeout", "30"]),
                   "Recovery mounts only the exact APFS leaf belonging to the owned image")
        try expect(!recoveryCommands.contains(where: { ["attach", "create", "detach"].contains($0.first ?? "") }),
                   "An already attached image is not reattached, recreated, or detached")

        func preparedFixture(_ name: String) throws -> (Fixture, APFSGameVolume.Record) {
            let item = try fixture(name)
            let prepared = try item.helper.prepareInstallation(at: item.destination,
                cancellation: InstallCancellation(), progress: { _ in })
            guard let record = prepared.record else { throw LauncherFailure("Managed fixture record is missing") }
            return (item, record)
        }
        let (failedMount, failedMountRecord) = try preparedFixture("failed-volume-mount")
        failedMount.mounted = false
        failedMount.mountStatus = 112
        failedMount.mountAfterAttempt = false
        failedMount.mountError = "Injected Disk Arbitration mount failure"
        failedMount.gameRunning = true
        let previousOwnership = try JSONDecoder().decode(APFSGameVolume.Record.self,
            from: Data(contentsOf: APFSGameVolume.ownershipURL(for: failedMountRecord.imageURL)))
        let failureStart = failedMount.commands.count
        let mountError = try rejection("an attached APFS leaf cannot be mounted") {
            _ = try failedMount.helper.remount(failedMountRecord,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        let commandFailure = mountError as? APFSGameVolume.CommandFailure
        try expect(commandFailure?.stage == "mountvol" && commandFailure?.code == 112 &&
                   commandFailure?.detail.contains("Injected Disk Arbitration mount failure") == true,
                   "Mount failures preserve their operation, exit code, and diagnostic detail")
        let remainingOwnership = try JSONDecoder().decode(APFSGameVolume.Record.self,
            from: Data(contentsOf: APFSGameVolume.ownershipURL(for: failedMountRecord.imageURL)))
        try expect(remainingOwnership == previousOwnership && files.fileExists(atPath: failedMountRecord.imageURL.path),
                   "A failed volume mount preserves the existing image and ownership record")
        try expect(!failedMount.commands.dropFirst(failureStart).contains(where: {
            ["attach", "create", "detach", "repair", "erase"].contains($0.first ?? "")
        }), "A failed volume mount has no destructive or image replacement fallback")

        let (racedMount, racedRecord) = try preparedFixture("mount-completion-race")
        racedMount.mounted = false
        racedMount.mountStatus = 1
        racedMount.mountAfterAttempt = true
        racedMount.mountError = "Injected stale mount status"
        let raceStart = racedMount.commands.count
        let raced = try racedMount.helper.remount(racedRecord,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(raced.destination.standardizedFileURL.path ==
                   racedMount.mount.appendingPathComponent(racedRecord.relativeGameFolder, isDirectory: true).standardizedFileURL.path,
                   "Observed mounted state wins when mountvol reports a stale failure")
        try expect(racedMount.commands.dropFirst(raceStart).filter { $0.first == "info" }.count >= 2,
                   "Recovery re-reads the exact image state after a mount attempt")

        func staleFixture(_ name: String) throws -> (Fixture, APFSGameVolume.Record) {
            let (item, record) = try preparedFixture(name)
            item.mounted = false
            item.mountStatus = 112
            item.mountAfterAttempt = false
            item.mountError = "Injected EIO: unable to read APFS container superblock"
            item.infoCalls = 0
            return (item, record)
        }
        func preserved(_ item: Fixture, _ record: APFSGameVolume.Record) throws -> Bool {
            let saved = try JSONDecoder().decode(APFSGameVolume.Record.self,
                from: Data(contentsOf: APFSGameVolume.ownershipURL(for: record.imageURL)))
            return FileManager.default.fileExists(atPath: record.imageURL.path) && saved == record
        }

        let (stale, staleRecord) = try staleFixture("reconnect-stale-attachment")
        let staleStart = stale.commands.count
        let reconnected = try stale.helper.remount(staleRecord,
            cancellation: InstallCancellation(), progress: { _ in })
        let reconnectCommands = Array(stale.commands.dropFirst(staleStart))
        try expect(reconnected.record?.volumeUUID == staleRecord.volumeUUID &&
                   reconnected.destination.path == stale.mount.appendingPathComponent(staleRecord.relativeGameFolder).path,
                   "A stale owned attachment reconnects to the same UUID and mounted game folder")
        try expect(reconnectCommands.filter { $0.first == "detach" } == [["detach", "/dev/disk901"]],
                   "Recovery detaches only the exact image's whole GPT device without force")
        try expect(reconnectCommands.filter { $0.first == "attach" } ==
                   [["attach", "-plist", "-nobrowse", "-noautofsck", "-owners", "on", staleRecord.imagePath]],
                   "Recovery reattaches the same image with automatic filesystem checking disabled")
        let detachIndex = reconnectCommands.firstIndex { $0.first == "detach" }!
        let attachIndex = reconnectCommands.firstIndex { $0.first == "attach" }!
        try expect(reconnectCommands[..<detachIndex].filter { $0.first == "info" }.count >= 3 &&
                   reconnectCommands[(detachIndex + 1)..<attachIndex].contains(["info", "-plist"]),
                   "Recovery refreshes ownership state before detach and confirms absence before reattach")
        let stalePreserved = try preserved(stale, reconnected.record!)
        try expect(!reconnectCommands.contains(where: { ["create", "repair", "erase", "resize", "compact"].contains($0.first ?? "") }) && stalePreserved,
                   "Reconnect preserves the existing image and never formats, repairs, or recreates it")

        for (name, metadata, atInfo) in [
            ("existing-shadow-path", ["shadow-path": "/tmp/existing-recovery.shadow"] as [String: Any], 1),
            ("shadow-paths-after-mount", ["shadow-paths": ["/tmp/existing-recovery.shadow"]] as [String: Any], 2),
            ("shadow-added-before-detach", ["shadow-path": "/tmp/existing-recovery.shadow"] as [String: Any], 3)
        ] {
            let (item, savedRecord) = try staleFixture(name)
            item.beforeInfo = { [unowned item] count in if count == atInfo { item.shadowMetadata = metadata } }
            let first = item.commands.count
            _ = try rejection("automatic reconnect cannot discard an existing shadow overlay") {
                _ = try item.helper.remount(savedRecord, cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(!item.commands.dropFirst(first).contains(where: { ["detach", "attach", "create"].contains($0.first ?? "") }),
                       "Shadow metadata in any pre-detach state prevents automatic image reconnect")
            try expect(try preserved(item, savedRecord), "A shadow-backed connection preserves its image and ownership")
        }

        let (lockedMount, lockedRecord) = try preparedFixture("whole-mount-serialized")
        do {
            let lockURL = lockedRecord.imageURL.appendingPathExtension("firestorm.lock")
            let descriptor = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw LauncherFailure("Could not create the temporary operation lock") }
            defer { _ = flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw LauncherFailure("Could not hold the temporary operation lock") }
            let first = lockedMount.commands.count
            let started = Date()
            _ = try rejection("a second normal mount cannot race an existing image operation") {
                _ = try lockedMount.helper.remount(lockedRecord, cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(Date().timeIntervalSince(started) < 2,
                       "A held image-operation lock fails promptly instead of blocking")
            try expect(lockedMount.commands.count == first,
                       "The whole mount operation is serialized before any hdiutil command")
            try expect(try preserved(lockedMount, lockedRecord), "Lock contention preserves the existing image and record")
        }
        let afterUnlock = try lockedMount.helper.remount(lockedRecord,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(afterUnlock.record?.volumeUUID == lockedRecord.volumeUUID,
                   "A normal mount succeeds after the other image operation releases its lock")

        let (cachedMount, cachedRecord) = try staleFixture("cached-mount-with-missing-status")
        cachedMount.inspectionReportsMounted = true
        let cachedStart = cachedMount.commands.count
        let cached = try cachedMount.helper.remount(cachedRecord,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(cached.record?.volumeUUID == cachedRecord.volumeUUID &&
                   !cachedMount.commands.dropFirst(cachedStart).contains(where: { ["detach", "attach"].contains($0.first ?? "") }),
                   "A valid cached UUID and marker prevent reconnect when status omits the mounted volume")

        for (name, writeable) in [("readonly-attachment", Optional(false)), ("unknown-writeability", nil)] {
            let (item, savedRecord) = try staleFixture(name)
            item.attachmentWriteable = writeable
            let first = item.commands.count
            _ = try rejection("a non-writable or unclassified attachment cannot reconnect automatically") {
                _ = try item.helper.remount(savedRecord, cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(!item.commands.dropFirst(first).contains(where: { ["detach", "attach", "create"].contains($0.first ?? "") }),
                       "Automatic reconnect requires an explicitly writable attachment")
            try expect(try preserved(item, savedRecord), "Rejected reconnect preserves its image and ownership")
        }

        for (name, uuid, completed) in [("unknown-reconnect-uuid", Optional<String>.none, true),
                                        ("invalid-reconnect-uuid", Optional("not-a-uuid"), true),
                                        ("incomplete-reconnect-record", Optional("22222222-2222-2222-2222-222222222222"), false)] {
            let (item, savedRecord) = try staleFixture(name)
            var incomplete = savedRecord
            incomplete.volumeUUID = uuid
            incomplete.creationComplete = completed
            try JSONEncoder().encode(incomplete).write(to: APFSGameVolume.ownershipURL(for: incomplete.imageURL))
            let first = item.commands.count
            _ = try rejection("a known completed UUID is required for automatic reconnect") {
                _ = try item.helper.remount(incomplete, cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(!item.commands.dropFirst(first).contains(where: { ["detach", "attach", "create"].contains($0.first ?? "") }),
                       "Unproven ownership never authorizes a device detach")
            try expect(try preserved(item, incomplete), "Unproven ownership metadata remains unchanged")
        }

        let invalidWholeDevices: [(String, [[String: Any]])] = [
            ("missing-whole-device", [["dev-entry": Fixture.leaf, "content-hint": Fixture.apfsLeafHint]]),
            ("malformed-whole-device", [["dev-entry": "/dev/disk901; unexpected", "content-hint": "GUID_partition_scheme"],
                                       ["dev-entry": Fixture.leaf, "content-hint": Fixture.apfsLeafHint]]),
            ("partition-is-not-whole", [["dev-entry": "/dev/disk901s2", "content-hint": "GUID_partition_scheme"],
                                      ["dev-entry": Fixture.leaf, "content-hint": Fixture.apfsLeafHint]]),
            ("multiple-whole-devices", [["dev-entry": "/dev/disk901", "content-hint": "GUID_partition_scheme"],
                                       ["dev-entry": "/dev/disk903", "content-hint": "GUID_partition_scheme"],
                                       ["dev-entry": Fixture.leaf, "content-hint": Fixture.apfsLeafHint]])
        ]
        for (name, entities) in invalidWholeDevices {
            let (item, savedRecord) = try staleFixture(name)
            item.unmountedEntities = entities
            let first = item.commands.count
            _ = try rejection("only one safe whole GPT device may be detached") {
                _ = try item.helper.remount(savedRecord, cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(!item.commands.dropFirst(first).contains(where: { ["detach", "attach", "create"].contains($0.first ?? "") }),
                       "Malformed, missing, or ambiguous whole-image devices are never detached")
        }

        let (mountedEntity, mountedEntityRecord) = try staleFixture("some-entity-already-mounted")
        mountedEntity.unmountedEntities = [["dev-entry": "/dev/disk901", "content-hint": "GUID_partition_scheme"],
            ["dev-entry": Fixture.leaf, "content-hint": Fixture.apfsLeafHint],
            ["dev-entry": "/dev/disk901s1", "mount-point": mountedEntity.backing.path]]
        let mountedEntityStart = mountedEntity.commands.count
        _ = try rejection("another entity of the attachment is mounted") {
            _ = try mountedEntity.helper.remount(mountedEntityRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(!mountedEntity.commands.dropFirst(mountedEntityStart).contains(where: { ["detach", "attach"].contains($0.first ?? "") }),
                   "An attachment with any mounted filesystem is never detached")

        let (changedState, changedStateRecord) = try staleFixture("reconnect-state-changed")
        changedState.beforeInfo = { [unowned changedState] count in
            if count == 3 {
                changedState.unmountedEntities = [["dev-entry": "/dev/disk911", "content-hint": "GUID_partition_scheme"],
                    ["dev-entry": "/dev/disk912s1", "content-hint": Fixture.apfsLeafHint]]
            }
        }
        let changedStateStart = changedState.commands.count
        _ = try rejection("the attachment changed between the mount failure and detach") {
            _ = try changedState.helper.remount(changedStateRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(!changedState.commands.dropFirst(changedStateStart).contains(where: { ["detach", "attach"].contains($0.first ?? "") }),
                   "A changed device binding is rejected by the last pre-detach refresh")

        let (becameMounted, becameMountedRecord) = try staleFixture("mounted-before-reconnect")
        becameMounted.beforeInfo = { [unowned becameMounted] count in if count == 3 { becameMounted.mounted = true } }
        let becameMountedStart = becameMounted.commands.count
        let lateMounted = try becameMounted.helper.remount(becameMountedRecord,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(lateMounted.record?.volumeUUID == becameMountedRecord.volumeUUID &&
                   !becameMounted.commands.dropFirst(becameMountedStart).contains(where: { ["detach", "attach"].contains($0.first ?? "") }),
                   "A concurrent successful mount is reused without detaching it")

        let (lateGame, lateGameRecord) = try staleFixture("game-started-before-reconnect")
        lateGame.beforeInfo = { [unowned lateGame] count in if count == 3 { lateGame.gameRunning = true } }
        let lateGameStart = lateGame.commands.count
        _ = try rejection("the game starts while reconnect is being prepared") {
            _ = try lateGame.helper.remount(lateGameRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(!lateGame.commands.dropFirst(lateGameStart).contains(where: { ["detach", "attach"].contains($0.first ?? "") }),
                   "The game-running guard is checked again immediately before detach")

        let (detachFailure, detachRecord) = try staleFixture("reconnect-detach-failure")
        detachFailure.detachStatus = 16
        detachFailure.detachError = "Injected EIO while detaching image device"
        let detachFailureStart = detachFailure.commands.count
        let detachError = try rejection("a failed detach cannot be followed by attach") {
            _ = try detachFailure.helper.remount(detachRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        let typedDetachError = detachError as? APFSGameVolume.CommandFailure
        try expect(typedDetachError?.stage == "detach" && typedDetachError?.code == 16 &&
                   typedDetachError?.detail.contains("Injected EIO") == true,
                   "Detach diagnostics retain the exact stage, exit code, and I/O detail")
        let detachPreserved = try preserved(detachFailure, detachRecord)
        try expect(!detachFailure.commands.dropFirst(detachFailureStart).contains(where: { ["attach", "create", "repair"].contains($0.first ?? "") }) && detachPreserved,
                   "Detach failure preserves the attached image and never starts a replacement attachment")

        let (cancelReconnect, cancelReconnectRecord) = try staleFixture("cancel-after-detach")
        let reconnectToken = InstallCancellation()
        cancelReconnect.afterDetach = { reconnectToken.cancel() }
        let cancelReconnectStart = cancelReconnect.commands.count
        _ = try rejection("cancellation after detach is a safe resumable boundary") {
            _ = try cancelReconnect.helper.remount(cancelReconnectRecord, cancellation: reconnectToken, progress: { _ in })
        }
        let cancelledPreserved = try preserved(cancelReconnect, cancelReconnectRecord)
        try expect(!cancelReconnect.attached && cancelledPreserved &&
                   !cancelReconnect.commands.dropFirst(cancelReconnectStart).contains(where: { ["attach", "create"].contains($0.first ?? "") }),
                   "Cancellation after detach leaves the original image and reconnect record intact")
        cancelReconnect.afterDetach = nil
        let resumedReconnect = try cancelReconnect.helper.remount(cancelReconnectRecord,
            cancellation: InstallCancellation(), progress: { _ in })
        try expect(resumedReconnect.record?.volumeUUID == cancelReconnectRecord.volumeUUID,
                   "A new operation can reattach the same image after a paused reconnect")

        let (attachFailure, attachFailureRecord) = try staleFixture("reconnect-attach-failure")
        attachFailure.attachStatus = 6
        attachFailure.attachError = "Injected EIO while reading sparsebundle bands"
        let attachFailureStart = attachFailure.commands.count
        let attachError = try rejection("reconnecting the old image fails") {
            _ = try attachFailure.helper.remount(attachFailureRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        let typedAttachError = attachError as? APFSGameVolume.CommandFailure
        try expect(typedAttachError?.stage == "attach" && typedAttachError?.code == 6 &&
                   typedAttachError?.detail.contains("Injected EIO") == true,
                   "Reattach failures preserve their original I/O diagnostics")
        let failedReconnectCommands = Array(attachFailure.commands.dropFirst(attachFailureStart))
        let attachFailurePreserved = try preserved(attachFailure, attachFailureRecord)
        try expect(failedReconnectCommands.filter { $0.first == "detach" }.count == 1 &&
                   failedReconnectCommands.filter { $0.first == "attach" }.count == 1 &&
                   !failedReconnectCommands.contains(where: { ["create", "repair", "erase"].contains($0.first ?? "") }) &&
                   attachFailurePreserved,
                   "Failed reconnect attempts only one cycle and never recreates or repairs the image")

        let (stillBroken, stillBrokenRecord) = try staleFixture("reconnect-still-unmounted")
        stillBroken.mountAfterAttach = false
        let stillBrokenStart = stillBroken.commands.count
        _ = try rejection("the filesystem remains unmounted after a fresh attachment") {
            _ = try stillBroken.helper.remount(stillBrokenRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        let stillBrokenCommands = Array(stillBroken.commands.dropFirst(stillBrokenStart))
        try expect(stillBrokenCommands.filter { $0.first == "detach" }.count == 1 &&
                   stillBrokenCommands.filter { $0.first == "attach" }.count == 1,
                   "Persistent mount failure cannot loop through repeated detach and attach cycles")
        try expect(try preserved(stillBroken, stillBrokenRecord), "A persistent mount failure retains all image data and identity")

        for changedIdentity in ["uuid", "marker"] {
            let (item, savedRecord) = try staleFixture("reconnect-invalid-" + changedIdentity)
            item.afterDetach = {
                if changedIdentity == "uuid" { item.mountedUUID = "33333333-3333-3333-3333-333333333333" }
                else {
                    let markerURL = item.mount.appendingPathComponent(APFSGameVolume.markerName)
                    if let data = try? Data(contentsOf: markerURL),
                       var marker = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                        marker["identifier"] = UUID().uuidString
                        try? JSONSerialization.data(withJSONObject: marker).write(to: markerURL)
                    }
                }
            }
            _ = try rejection("a freshly reattached volume still requires the old UUID and ownership marker") {
                _ = try item.helper.remount(savedRecord, cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(try preserved(item, savedRecord), "A reattach identity mismatch never overwrites the saved record")
        }

        let (readOnlyMount, readOnlyRecord) = try preparedFixture("read-only-diagnostic-mount")
        let readOnlyOwnershipURL = APFSGameVolume.ownershipURL(for: readOnlyRecord.imageURL)
        let readOnlyOwnership = try Data(contentsOf: readOnlyOwnershipURL)
        readOnlyMount.mountedReadOnly = true
        let readOnlyStart = readOnlyMount.commands.count
        let readOnlyError = try rejection("a diagnostic read-only volume cannot be used for game operations") {
            _ = try readOnlyMount.helper.remount(readOnlyRecord,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(readOnlyError.localizedDescription.contains(L("The APFS game volume is mounted read-only. Reconnect it with read/write access before installing or launching the game.")),
                   "A read-only mount produces a clear read/write reconnect instruction")
        try expect(!readOnlyMount.helper.isMounted(readOnlyRecord),
                   "The cheap usability check rejects a read-only diagnostic mount")
        try expect(readOnlyMount.commands.dropFirst(readOnlyStart).allSatisfy { $0.first == "info" },
                   "A read-only mount is never detached, reattached, repaired, or made writable automatically")
        try expect(try Data(contentsOf: readOnlyOwnershipURL) == readOnlyOwnership,
                   "Rejecting a read-only mount preserves the existing ownership record")

        let invalidLeaves: [(String, [[String: Any]])] = [
            ("zero-apfs-leaf", [["dev-entry": "/dev/disk901s2", "content-hint": "7C3457EF-0000-11AA-AA11-00306543ECAC"]]),
            ("multiple-apfs-leaves", [
                ["dev-entry": Fixture.leaf, "content-hint": Fixture.apfsLeafHint],
                ["dev-entry": "/dev/disk902s2", "content-hint": Fixture.apfsLeafHint]]),
            ("unsafe-apfs-device", [["dev-entry": "/dev/disk902s1; unexpected", "content-hint": Fixture.apfsLeafHint]]),
            ("unknown-leaf-hint", [["dev-entry": Fixture.leaf, "content-hint": "unknown-filesystem", "volume-kind": "apfs"]]),
            ("container-is-not-volume", [["dev-entry": "/dev/disk901s2", "content-hint": "Apple_APFS", "volume-kind": "apfs"]])
        ]
        for (name, entities) in invalidLeaves {
            let (item, savedRecord) = try preparedFixture(name)
            item.mounted = false
            item.unmountedEntities = entities
            let first = item.commands.count
            _ = try rejection("ambiguous or invalid APFS volume candidate") {
                _ = try item.helper.remount(savedRecord, cancellation: InstallCancellation(), progress: { _ in })
            }
            try expect(!item.commands.dropFirst(first).contains(where: { ["mountvol", "attach", "create", "detach"].contains($0.first ?? "") }),
                       "Invalid or ambiguous leaf metadata never reaches a mount or image mutation")
        }
        let (foreignLeaf, foreignLeafRecord) = try preparedFixture("foreign-image-leaf")
        foreignLeaf.mounted = false
        foreignLeaf.unmountedEntities = []
        foreignLeaf.additionalImages = [["image-path": foreignLeaf.root.appendingPathComponent("foreign.sparsebundle").path,
                                        "system-entities": [["dev-entry": Fixture.leaf, "content-hint": Fixture.apfsLeafHint]]]]
        let foreignLeafStart = foreignLeaf.commands.count
        _ = try rejection("only another image supplies an APFS leaf") {
            _ = try foreignLeaf.helper.remount(foreignLeafRecord,
                cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(!foreignLeaf.commands.dropFirst(foreignLeafStart).contains(where: { $0.first == "mountvol" }),
                   "A valid leaf from a foreign image cannot be adopted for recovery")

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
        wrongUUID.mounted = false
        wrongUUID.mountedUUID = "33333333-3333-3333-3333-333333333333"
        _ = try rejection("mounted volume UUID differs from the saved record") {
            _ = try wrongUUID.helper.remount(uuidRecord, cancellation: InstallCancellation(), progress: { _ in })
        }
        try expect(wrongUUID.commands.filter { $0.first == "create" }.count == 1,
                   "A volume identity mismatch never recreates the backing image")
        try expect(wrongUUID.commands.filter { $0.first == "mountvol" }.count == 1,
                   "A remounted volume must still pass the saved UUID check")

        let wrongMarker = try fixture("wrong-mounted-marker")
        let markerPrepared = try wrongMarker.helper.prepareInstallation(at: wrongMarker.destination,
            cancellation: InstallCancellation(), progress: { _ in })
        guard let markerRecord = markerPrepared.record else { throw LauncherFailure("Marker test record is missing") }
        wrongMarker.mounted = false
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
        try expect(wrongMarker.commands.filter { $0.first == "mountvol" }.count == 1,
                   "A remounted volume must still pass its ownership marker check")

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
        // Removal exercises only fixture files and a synthetic Trash folder.
        // The real external SSD and the user's Trash are never touched.
        func trashMover(_ item: Fixture, moved: inout [URL]) throws -> (URL) throws -> URL? {
            let destination = item.root.appendingPathComponent("synthetic-trash", isDirectory: true)
            try files.createDirectory(at: destination, withIntermediateDirectories: true)
            return { source in
                let target = destination.appendingPathComponent(source.lastPathComponent)
                try files.moveItem(at: source, to: target)
                return target
            }
        }
        let (removeMounted, removeMountedRecord) = try preparedFixture("remove-mounted-image")
        let removeMountedTarget = try removeMounted.helper.removalTarget(for: removeMountedRecord)
        let mutableClient = removeMounted.mount.appendingPathComponent(removeMountedRecord.relativeGameFolder)
        try files.createDirectory(at: mutableClient, withIntermediateDirectories: true)
        try Data("changed files and extra user content".utf8).write(to: mutableClient.appendingPathComponent("extra.txt"))
        try Data("new bands".utf8).write(to: removeMountedRecord.imageURL.appendingPathComponent("changed-band"))
        let removeMountedStart = removeMounted.commands.count
        var movedMounted = [URL]()
        let mountedMover = try trashMover(removeMounted, moved: &movedMounted)
        try removeMounted.helper.trash(removeMountedRecord, confirmed: removeMountedTarget) { source in
            movedMounted.append(source)
            return try mountedMover(source)
        }
        try expect(movedMounted == removeMountedTarget.files,
                   "Managed deletion moves the entire image, then its lock, then the ownership commit")
        try expect(removeMountedTarget.files.allSatisfy { !files.fileExists(atPath: $0.path) },
                   "Successful removal cleans all owned backing image files")
        try expect(files.fileExists(atPath: removeMounted.root.appendingPathComponent("synthetic-trash/Firestorm Midnight.sparsebundle/changed-band").path),
                   "Changed game-image contents are preserved in the recoverable Trash move")
        try expect(removeMounted.commands.dropFirst(removeMountedStart).filter { $0.first == "detach" } == [["detach", "/dev/disk901"]],
                   "Mounted deletion normally detaches only the exact whole image device")
        try expect(!removeMounted.commands.dropFirst(removeMountedStart).contains(where: { $0.contains("-force") || ["create", "attach", "mountvol"].contains($0.first ?? "") }),
                   "Removal never forces detach, reattaches, repairs or recreates an image")

        let (removeDetached, removeDetachedRecord) = try preparedFixture("remove-detached-image")
        removeDetached.attached = false
        let removeDetachedTarget = try removeDetached.helper.removalTarget(for: removeDetachedRecord)
        let detachedStart = removeDetached.commands.count
        var detachedFiles = [URL]()
        let detachedMover = try trashMover(removeDetached, moved: &detachedFiles)
        try removeDetached.helper.trash(removeDetachedRecord, confirmed: removeDetachedTarget, moveToTrash: detachedMover)
        try expect(!removeDetached.commands.dropFirst(detachedStart).contains(where: { $0.first == "detach" }),
                   "An already disconnected owned image can be removed without mounting it")
        try expect(!files.fileExists(atPath: removeDetachedRecord.imagePath), "Detached image is moved to the synthetic Trash")

        let (removeReadOnly, removeReadOnlyRecord) = try preparedFixture("remove-readonly-image")
        removeReadOnly.mountedReadOnly = true
        let readOnlyTarget = try removeReadOnly.helper.removalTarget(for: removeReadOnlyRecord)
        var readOnlyFiles = [URL]()
        try removeReadOnly.helper.trash(removeReadOnlyRecord, confirmed: readOnlyTarget,
                                        moveToTrash: trashMover(removeReadOnly, moved: &readOnlyFiles))
        try expect(!files.fileExists(atPath: removeReadOnlyRecord.imagePath),
                   "Read-only diagnostic mounts can be detached for owned-image removal without changing their access mode")

        let (busyImage, busyImageRecord) = try preparedFixture("remove-busy-image")
        let busyImageTarget = try busyImage.helper.removalTarget(for: busyImageRecord)
        busyImage.detachStatus = 16
        var busyMoveCalled = false
        _ = try rejection("busy image detach during removal") {
            try busyImage.helper.trash(busyImageRecord, confirmed: busyImageTarget) { _ in busyMoveCalled = true; return nil }
        }
        try expect(!busyMoveCalled && busyImageTarget.files.allSatisfy { files.fileExists(atPath: $0.path) },
                   "A failed normal detach preserves the complete image, ownership and lock")

        let (removeRollback, removeRollbackRecord) = try preparedFixture("remove-trash-rollback")
        let rollbackTarget = try removeRollback.helper.removalTarget(for: removeRollbackRecord)
        let originalOwnership = try Data(contentsOf: APFSGameVolume.ownershipURL(for: removeRollbackRecord.imageURL))
        var rollbackMoved = [URL]()
        let rollbackMover = try trashMover(removeRollback, moved: &rollbackMoved)
        _ = try rejection("a failed final ownership Trash move") {
            try removeRollback.helper.trash(removeRollbackRecord, confirmed: rollbackTarget) { source in
                if source == APFSGameVolume.ownershipURL(for: removeRollbackRecord.imageURL) {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
                return try rollbackMover(source)
            }
        }
        try expect(rollbackTarget.files.allSatisfy { files.fileExists(atPath: $0.path) },
                   "A failed final move restores the prior image and held lock from Trash")
        try expect(try Data(contentsOf: APFSGameVolume.ownershipURL(for: removeRollbackRecord.imageURL)) == originalOwnership,
                   "Rollback preserves the completed ownership record byte for byte")
        try expect(try removeRollback.helper.removalTarget(for: removeRollbackRecord) == rollbackTarget,
                   "A fully rolled-back image retains its confirmed identity for retry")

        let (removeChanged, removeChangedRecord) = try preparedFixture("remove-image-replaced")
        let changedTarget = try removeChanged.helper.removalTarget(for: removeChangedRecord)
        try files.moveItem(at: removeChangedRecord.imageURL, to: removeChanged.backing.appendingPathComponent("original-image"))
        try files.createDirectory(at: removeChangedRecord.imageURL, withIntermediateDirectories: false)
        var changedMoveCalled = false
        _ = try rejection("image directory replaced after confirmation") {
            try removeChanged.helper.trash(removeChangedRecord, confirmed: changedTarget) { _ in changedMoveCalled = true; return nil }
        }
        try expect(!changedMoveCalled, "A replacement image directory is never removed using an old confirmation")

        let (removeForeign, removeForeignRecord) = try preparedFixture("remove-foreign-ownership")
        let foreignTarget = try removeForeign.helper.removalTarget(for: removeForeignRecord)
        let foreignOwnership = APFSGameVolume.Record(identifier: UUID().uuidString, imagePath: removeForeignRecord.imagePath,
            requestedDestinationPath: removeForeignRecord.requestedDestinationPath, relativeGameFolder: removeForeignRecord.relativeGameFolder,
            volumeUUID: removeForeignRecord.volumeUUID, mountPath: removeForeignRecord.mountPath, creationComplete: true)
        try JSONEncoder().encode(foreignOwnership).write(to: APFSGameVolume.ownershipURL(for: removeForeignRecord.imageURL))
        _ = try rejection("ownership changed after removal confirmation") {
            try removeForeign.helper.trash(removeForeignRecord, confirmed: foreignTarget) { _ in
                throw LauncherFailure("No foreign file should reach the Trash mover")
            }
        }
        try expect(files.fileExists(atPath: removeForeignRecord.imagePath), "Foreign ownership preserves the backing image")

        let (removeShadow, removeShadowRecord) = try preparedFixture("remove-shadow-attachment")
        let shadowTarget = try removeShadow.helper.removalTarget(for: removeShadowRecord)
        removeShadow.shadowMetadata = ["shadow-path": "/tmp/foreign-overlay.shadow"]
        let shadowStart = removeShadow.commands.count
        _ = try rejection("image with an attached shadow overlay") {
            try removeShadow.helper.trash(removeShadowRecord, confirmed: shadowTarget) { _ in nil }
        }
        try expect(!removeShadow.commands.dropFirst(shadowStart).contains(where: { $0.first == "detach" }),
                   "A shadow attachment is never detached as part of ordinary image removal")

        let (removeWrongVolume, removeWrongVolumeRecord) = try preparedFixture("remove-wrong-volume")
        let wrongTarget = try removeWrongVolume.helper.removalTarget(for: removeWrongVolumeRecord)
        removeWrongVolume.mountedUUID = UUID().uuidString
        let wrongStart = removeWrongVolume.commands.count
        _ = try rejection("mounted image UUID changed") {
            try removeWrongVolume.helper.trash(removeWrongVolumeRecord, confirmed: wrongTarget) { _ in nil }
        }
        try expect(!removeWrongVolume.commands.dropFirst(wrongStart).contains(where: { $0.first == "detach" }),
                   "A mounted volume with the wrong UUID is never detached")

        let (removeActive, removeActiveRecord) = try preparedFixture("remove-running-game")
        let activeTarget = try removeActive.helper.removalTarget(for: removeActiveRecord)
        removeActive.gameRunning = true
        let activeStart = removeActive.commands.count
        _ = try rejection("game running before image removal") {
            try removeActive.helper.trash(removeActiveRecord, confirmed: activeTarget) { _ in nil }
        }
        try expect(removeActive.commands.count == activeStart, "A running game blocks removal before any disk-management command")

        let (removeLateGame, removeLateGameRecord) = try preparedFixture("remove-late-game")
        let lateTarget = try removeLateGame.helper.removalTarget(for: removeLateGameRecord)
        removeLateGame.infoCalls = 0
        removeLateGame.beforeInfo = { count in if count == 2 { removeLateGame.gameRunning = true } }
        let lateStart = removeLateGame.commands.count
        _ = try rejection("game starts immediately before removal detach") {
            try removeLateGame.helper.trash(removeLateGameRecord, confirmed: lateTarget) { _ in nil }
        }
        try expect(!removeLateGame.commands.dropFirst(lateStart).contains(where: { $0.first == "detach" }),
                   "The game guard is refreshed immediately before detaching the image")

        let (removeReattached, removeReattachedRecord) = try preparedFixture("remove-concurrent-attach")
        let reattachedTarget = try removeReattached.helper.removalTarget(for: removeReattachedRecord)
        removeReattached.afterDetach = { removeReattached.attached = true }
        var reattachedMoveCalled = false
        _ = try rejection("image attached again after removal detach") {
            try removeReattached.helper.trash(removeReattachedRecord, confirmed: reattachedTarget) { _ in reattachedMoveCalled = true; return nil }
        }
        try expect(!reattachedMoveCalled && files.fileExists(atPath: removeReattachedRecord.imagePath),
                   "A concurrently reattached image is preserved before Trash moves")

        let (removeLocked, removeLockedRecord) = try preparedFixture("remove-active-download-lock")
        let lockedTarget = try removeLocked.helper.removalTarget(for: removeLockedRecord)
        let lockedRoot = removeLocked.mount.appendingPathComponent(removeLockedRecord.relativeGameFolder)
        let clientLock = try LauncherCore().acquireLock(lockedRoot)
        let lockStart = removeLocked.commands.count
        _ = try rejection("another launcher holds the image's game installation lock") {
            try removeLocked.helper.trash(removeLockedRecord, confirmed: lockedTarget) { _ in nil }
        }
        LauncherCore.releaseLock(clientLock)
        try expect(!removeLocked.commands.dropFirst(lockStart).contains(where: { $0.first == "detach" }),
                   "An active download's installation lock blocks image detachment")

        let (removeMissingLock, missingLockRecord) = try preparedFixture("remove-missing-lock-file")
        try files.removeItem(at: missingLockRecord.imageURL.appendingPathExtension("firestorm.lock"))
        let missingLockTarget = try removeMissingLock.helper.removalTarget(for: missingLockRecord)
        var missingLockMoves = [URL]()
        try removeMissingLock.helper.trash(missingLockRecord, confirmed: missingLockTarget,
            moveToTrash: trashMover(removeMissingLock, moved: &missingLockMoves))
        try expect(missingLockTarget.files.allSatisfy { !files.fileExists(atPath: $0.path) },
                   "An absent lock is safely created for deletion and cleaned with the image")

        let (removeLockRace, lockRaceRecord) = try preparedFixture("remove-lock-path-replaced")
        let lockRaceTarget = try removeLockRace.helper.removalTarget(for: lockRaceRecord)
        let lockRacePath = lockRaceRecord.imageURL.appendingPathExtension("firestorm.lock")
        removeLockRace.infoCalls = 0
        removeLockRace.beforeInfo = { count in
            if count == 2 {
                try! files.moveItem(at: lockRacePath, to: removeLockRace.backing.appendingPathComponent("held-original-lock"))
                try! Data("replacement connection lock".utf8).write(to: lockRacePath)
            }
        }
        let lockRaceStart = removeLockRace.commands.count
        _ = try rejection("the held connection lock was replaced at its path") {
            try removeLockRace.helper.trash(lockRaceRecord, confirmed: lockRaceTarget) { _ in nil }
        }
        try expect(!removeLockRace.commands.dropFirst(lockRaceStart).contains(where: { $0.first == "detach" }) &&
                   files.fileExists(atPath: lockRaceRecord.imagePath),
                   "A substituted lock cannot authorize detach or removal through the old held descriptor")
        return checks
    }

    private final class Fixture {
        static let leaf = "/dev/disk902s1"
        static let apfsLeafHint = "41504653-0000-11AA-AA11-00306543ECAC"
        let root: URL
        let backing: URL
        let mount: URL
        var destination: URL { backing.appendingPathComponent("Firestorm Midnight", isDirectory: true) }
        var commands = [[String]]()
        var attached = false
        var mounted = true
        var inspectionReportsMounted: Bool?
        var backingSupportsCloning = false
        var backingIsConnected = true
        var mountedUUID = "22222222-2222-2222-2222-222222222222"
        var mountedReadOnly = false
        var freeBytes: Int64? = 166 * 1024 * 1024 * 1024
        var attachOutput: Data?
        var afterCreate: (() -> Void)?
        var createFailuresRemaining = 0
        var additionalMounts = [URL]()
        var unmountedEntities: [[String: Any]]?
        var additionalImages = [[String: Any]]()
        var mountStatus: Int32 = 0
        var mountAfterAttempt = true
        var mountError = ""
        var gameRunning = false
        var attachmentWriteable: Bool? = true
        var detachStatus: Int32 = 0
        var detachError = ""
        var afterDetach: (() -> Void)?
        var attachStatus: Int32 = 0
        var attachError = ""
        var mountAfterAttach = true
        var infoCalls = 0
        var beforeInfo: ((Int) -> Void)?
        var shadowMetadata = [String: Any]()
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
                    if !attached || !(inspectionReportsMounted ?? mounted) {
                        return .init(fileSystem: "exfat", supportsCloning: false, uuid: nil)
                    }
                    return .init(fileSystem: "apfs", supportsCloning: true,
                                 uuid: mountedUUID, isReadOnly: mountedReadOnly)
                }, availableBytes: { [unowned self] _ in freeBytes },
                gameIsRunning: { [unowned self] in gameRunning })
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
            if !mounted {
                return unmountedEntities ?? [
                    ["dev-entry": "/dev/disk901", "content-hint": "GUID_partition_scheme"],
                    ["dev-entry": "/dev/disk901s2", "content-hint": "7C3457EF-0000-11AA-AA11-00306543ECAC"],
                    ["dev-entry": "/dev/disk902", "content-hint": "EF57347C-0000-11AA-AA11-00306543ECAC"],
                    ["dev-entry": Self.leaf, "content-hint": Self.apfsLeafHint]
                ]
            }
            return [["dev-entry": "/dev/disk901", "content-hint": "GUID_partition_scheme"]] +
                ([mount] + additionalMounts).map { ["mount-point": $0.path, "volume-kind": "apfs",
                    "content-hint": Self.apfsLeafHint, "dev-entry": Self.leaf] }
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
                infoCalls += 1
                beforeInfo?(infoCalls)
                var images: [[String: Any]] = attached && image != nil
                    ? [["image-path": image!.path, "system-entities": entities()]] : []
                if !images.isEmpty, let attachmentWriteable { images[0]["writeable"] = attachmentWriteable }
                if !images.isEmpty { images[0].merge(shadowMetadata, uniquingKeysWith: { _, new in new }) }
                images += additionalImages
                return .init(status: 0, output: try plist(["images": images]), error: "")
            case "attach":
                guard attachStatus == 0 else { return .init(status: attachStatus, output: Data(), error: attachError) }
                attached = true
                mounted = mountAfterAttach
                return .init(status: 0, output: try attachOutput ?? plist(["system-entities": entities()]), error: "")
            case "mountvol":
                guard arguments == ["mountvol", Self.leaf, "-plist", "-timeout", "30"] else {
                    throw LauncherFailure("The injected runner refused an unexpected mount target")
                }
                mounted = mountAfterAttempt
                return .init(status: mountStatus, output: Data(), error: mountError)
            case "detach":
                guard arguments == ["detach", "/dev/disk901"] else {
                    throw LauncherFailure("The injected runner refused an unsafe or forced detach target")
                }
                guard detachStatus == 0 else { return .init(status: detachStatus, output: Data(), error: detachError) }
                attached = false
                afterDetach?()
                return .init(status: 0, output: Data(), error: "")
            default: throw LauncherFailure("The injected runner refused an unexpected hdiutil operation")
            }
        }
    }
}
