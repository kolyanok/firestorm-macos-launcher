import Foundation
import Darwin
import CryptoKit

enum LauncherClientTransferTests {
    static func run() throws -> Int {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("firestorm-transfer-tests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        var checks = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try condition() else { throw LauncherFailure(message) }
            checks += 1
        }
        func rejects(_ message: String, _ operation: () throws -> Void) throws {
            do { try operation() } catch { checks += 1; return }
            throw LauncherFailure("Expected rejection: " + message)
        }
        func write(_ text: String, at url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func json(_ value: [String: Any], at url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: url)
        }
        func inspect(_ root: URL) throws -> GameInstallation {
            guard fm.fileExists(atPath: root.appendingPathComponent(".fixture").path) else { throw LauncherFailure("Missing copied client fixture") }
            let product = root.appendingPathComponent("_midnight_", isDirectory: true)
            return GameInstallation(root: root, product: product, app: product.appendingPathComponent("World of Warcraft.app"), version: GameInstallation.supportedVersion)
        }
        func fixture(_ name: String) throws -> GameInstallation {
            let root = work.appendingPathComponent(name, isDirectory: true)
            try write("client", at: root.appendingPathComponent(".fixture"))
            try write("archive bytes", at: root.appendingPathComponent("Data/data/data.000"))
            try write("saved settings", at: root.appendingPathComponent("_midnight_/WTF/Account/Player/SavedVariables.lua"))
            try write("addon code", at: root.appendingPathComponent("_midnight_/Interface/AddOns/Manual/Manual.lua"))
            try write("partial bytes", at: root.appendingPathComponent(".firestorm-full-download/downloads/chunk.cpatch.part"))
            try json(["root":root.path,"build":CleanInstaller.build,"locale":"enUS","firstArchive":4,"snapshotReady":true], at: root.appendingPathComponent(".firestorm-full-download/checkpoint.json"))
            try json(["root":root.path,"id":"backup"], at: root.appendingPathComponent(".firestorm-launcher-backups/backup/metadata.json"))
            let readonly = root.appendingPathComponent("_midnight_/readonly.bin")
            try write("read only executable", at: readonly)
            try fm.setAttributes([.posixPermissions:0o555], ofItemAtPath: readonly.path)
            return try inspect(root)
        }
        func plainVolume(_ free: Int64 = 100_000_000_000) -> APFSGameVolume {
            APFSGameVolume(runner: { _ in throw LauncherFailure("No image command expected") },
                           inspectVolume: { _ in .init(fileSystem:"apfs",supportsCloning:true,uuid:UUID().uuidString) },
                           availableBytes: { _ in free }, gameIsRunning: { false })
        }
        func engine(volume: APFSGameVolume? = nil, free: Int64? = 100_000_000_000,
                    inspection: ((URL) throws -> GameInstallation)? = nil,
                    running: @escaping () -> Bool = { false }) -> LauncherClientTransfer {
            LauncherClientTransfer(core:LauncherCore(resources:work),volume:volume ?? plainVolume(),
                                   inspect:inspection ?? inspect,availableBytes:{ _ in free },gameIsRunning:running,
                                   migrateAddonBackups:{ _,_ in })
        }
        func stage(in parent: URL) throws -> URL {
            guard let value = try fm.contentsOfDirectory(at:parent,includingPropertiesForKeys:nil).first(where:{$0.lastPathComponent.hasPrefix(".firestorm-transfer-")}) else { throw LauncherFailure("Missing retained transfer") }
            return value
        }
        let source = try fixture("Original")
        let destination = work.appendingPathComponent("Moved")
        let transfer = engine()
        let xattrFile = source.root.appendingPathComponent("Data/data/data.000")
        let xattrValue = Array("test-xattr".utf8)
        let setStatus = xattrValue.withUnsafeBytes { setxattr(xattrFile.path,"com.firestorm.transfer-test",$0.baseAddress,$0.count,0,0) }
        try expect(setStatus == 0,"Extended attribute fixture is writable")
        var events:[InstallProgress] = []
        let copied = try transfer.transfer(source,to:destination,cancellation:InstallCancellation(),progress:{events.append($0)})
        try expect(copied.installation.root.path == destination.path && copied.record == nil && copied.canTrashSource,"A direct client is selected at its complete new destination")
        try expect(try String(contentsOf:destination.appendingPathComponent("_midnight_/WTF/Account/Player/SavedVariables.lua"), encoding:.utf8) == "saved settings","Account settings survive transfer")
        try expect(try String(contentsOf:destination.appendingPathComponent("_midnight_/Interface/AddOns/Manual/Manual.lua"), encoding:.utf8) == "addon code","Manual add-ons survive transfer")
        try expect(try String(contentsOf:destination.appendingPathComponent(".firestorm-full-download/downloads/chunk.cpatch.part"), encoding:.utf8) == "partial bytes","Paused full-download bytes survive transfer")
        let resumed = try JSONSerialization.jsonObject(with:Data(contentsOf:destination.appendingPathComponent(".firestorm-full-download/checkpoint.json"))) as! [String:Any]
        try expect(resumed["root"] as? String == destination.path && resumed["firstArchive"] as? Int == 4,"Paused download checkpoint is rebound without losing its progress")
        let backup = try JSONSerialization.jsonObject(with:Data(contentsOf:destination.appendingPathComponent(".firestorm-launcher-backups/backup/metadata.json"))) as! [String:Any]
        try expect(backup["root"] as? String == destination.path,"Client backup metadata is rebound to the new root")
        try expect(fm.fileExists(atPath:source.root.appendingPathComponent(".fixture").path),"Transfer never removes its source")
        try transfer.validateOriginal(copied)
        checks += 1
        var copiedAttribute = [UInt8](repeating:0,count:64)
        let attributeCount = getxattr(destination.appendingPathComponent("Data/data/data.000").path,"com.firestorm.transfer-test",&copiedAttribute,copiedAttribute.count,0,0)
        try expect(attributeCount == xattrValue.count && Array(copiedAttribute.prefix(attributeCount)) == xattrValue,"Extended attributes survive the verified copy")
        let originalDate = try fm.attributesOfItem(atPath:xattrFile.path)[.modificationDate] as? Date
        let copiedDate = try fm.attributesOfItem(atPath:destination.appendingPathComponent("Data/data/data.000").path)[.modificationDate] as? Date
        try expect(originalDate == copiedDate,"File modification dates are preserved")
        try expect(events.last?.fraction == 1,"Completed transfer reports its final progress")
        let publishedResume = try transfer.transfer(source,to:destination,cancellation:InstallCancellation(),progress:{_ in})
        try expect(publishedResume.installation.root.path == destination.path,"A completed transfer can be recovered after publication before preferences were saved")
        try write("new setting",at:source.root.appendingPathComponent("_midnight_/WTF/new.lua"))
        try rejects("changed originals cannot be offered for source deletion") { try transfer.validateOriginal(copied) }

        let cleanupSource = try fixture("CleanupOriginal")
        let cleanupTarget = work.appendingPathComponent("CleanupTarget")
        let cleanup = try transfer.transfer(cleanupSource,to:cleanupTarget,cancellation:InstallCancellation(),progress:{_ in})
        try transfer.validateForSourceRemoval(cleanup)
        checks += 1
        try write("destination changed",at:cleanupTarget.appendingPathComponent("Data/data/data.000"))
        try rejects("a destination changed while confirmation is open blocks source deletion") { try transfer.validateForSourceRemoval(cleanup) }
        try fm.removeItem(at:cleanupTarget)
        try rejects("a removed destination cannot authorize deletion of the only remaining client") { try transfer.validateForSourceRemoval(cleanup) }
        try expect(fm.fileExists(atPath:cleanupSource.root.appendingPathComponent(".fixture").path),"Failed cleanup guards keep the source")

        let occupied = work.appendingPathComponent("Occupied")
        try write("keep",at:occupied.appendingPathComponent("foreign"))
        try rejects("existing destination is not replaced") { _ = try transfer.transfer(source,to:occupied,cancellation:InstallCancellation(),progress:{_ in}) }
        try expect(try String(contentsOf:occupied.appendingPathComponent("foreign"), encoding:.utf8) == "keep","Existing destination files remain unchanged")
        try rejects("copy inside the source is forbidden") { _ = try transfer.transfer(source,to:source.root.appendingPathComponent("nested"),cancellation:InstallCancellation(),progress:{_ in}) }
        try rejects("copy to an ancestor is forbidden") { _ = try transfer.transfer(source,to:work,cancellation:InstallCancellation(),progress:{_ in}) }
        try rejects("a running game blocks transfer") { _ = try engine(running:{true}).transfer(source,to:work.appendingPathComponent("Running"),cancellation:InstallCancellation(),progress:{_ in}) }
        try rejects("unknown capacity blocks a new copy") { _ = try engine(free:nil).transfer(source,to:work.appendingPathComponent("UnknownSpace"),cancellation:InstallCancellation(),progress:{_ in}) }
        try rejects("insufficient space blocks a new copy") { _ = try engine(free:1).transfer(source,to:work.appendingPathComponent("Full"),cancellation:InstallCancellation(),progress:{_ in}) }

        let missingDrive = URL(fileURLWithPath:"/Volumes/Firestorm-Transfer-Missing-"+UUID().uuidString,isDirectory:true)
        try rejects("a disconnected drive is never recreated as a local Volumes directory") { _ = try transfer.transfer(source,to:missingDrive.appendingPathComponent("Client"),cancellation:InstallCancellation(),progress:{_ in}) }
        try expect(!fm.fileExists(atPath:missingDrive.path),"Disconnected-drive validation creates no fallback mount directory")

        let external = try fixture("ExternalLink")
        try fm.createSymbolicLink(at:external.root.appendingPathComponent("outside"),withDestinationURL:work)
        try rejects("links outside the client are not followed or copied") { _ = try transfer.transfer(external,to:work.appendingPathComponent("ExternalDestination"),cancellation:InstallCancellation(),progress:{_ in}) }
        let internalLink = try fixture("InternalLink")
        try fm.createSymbolicLink(atPath:internalLink.root.appendingPathComponent("_midnight_/archive-link").path,withDestinationPath:"../Data/data/data.000")
        let internalResult = try transfer.transfer(internalLink,to:work.appendingPathComponent("InternalMoved"),cancellation:InstallCancellation(),progress:{_ in})
        try expect(try fm.destinationOfSymbolicLink(atPath:internalResult.installation.product.appendingPathComponent("archive-link").path) == "../Data/data/data.000","Internal relative links remain links without duplicating their targets")
        let aliasedParent = work.appendingPathComponent("AliasedParent")
        try fm.createSymbolicLink(at:aliasedParent,withDestinationURL:work)
        try rejects("destination parent links cannot redirect transfer") { _ = try transfer.transfer(source,to:aliasedParent.appendingPathComponent("Elsewhere"),cancellation:InstallCancellation(),progress:{_ in}) }

        let paused = try fixture("PausedOriginal")
        let pausedParent = work.appendingPathComponent("PauseTarget",isDirectory:true)
        try fm.createDirectory(at:pausedParent,withIntermediateDirectories:false)
        let pausedDestination = pausedParent.appendingPathComponent("Client")
        let token = InstallCancellation()
        try rejects("cancellation keeps a private completed copy for resume") {
            _ = try transfer.transfer(paused,to:pausedDestination,cancellation:token,progress:{value in
                if value.message == L("Checking copied client files…") { token.cancel() }
            })
        }
        let retained = try stage(in:pausedParent)
        try expect(fm.fileExists(atPath:retained.appendingPathComponent("client/_midnight_/readonly.bin").path) && !fm.fileExists(atPath:pausedDestination.path),"Paused files stay private until final verification")
        let finished = try transfer.transfer(paused,to:pausedDestination,cancellation:InstallCancellation(),progress:{_ in})
        try expect(try String(contentsOf:finished.installation.product.appendingPathComponent("readonly.bin"), encoding:.utf8) == "read only executable","Resuming also handles already-copied read-only files")

        let broken = try fixture("ChecksumOriginal")
        let brokenParent = work.appendingPathComponent("ChecksumTarget",isDirectory:true)
        try fm.createDirectory(at:brokenParent,withIntermediateDirectories:false)
        let brokenDestination = brokenParent.appendingPathComponent("Client")
        var damaged = false
        try rejects("destination corruption is detected before publishing") {
            _ = try transfer.transfer(broken,to:brokenDestination,cancellation:InstallCancellation(),progress:{value in
                if !damaged,value.message == L("Checking copied client files…"),let retained = try? stage(in:brokenParent) {
                    damaged = true
                    try? Data("corrupt bytes".utf8).write(to:retained.appendingPathComponent("client/Data/data/data.000"))
                }
            })
        }
        try expect(!fm.fileExists(atPath:brokenDestination.path),"A corrupted destination is never selected")
        _ = try transfer.transfer(broken,to:brokenDestination,cancellation:InstallCancellation(),progress:{_ in})
        try expect(try String(contentsOf:brokenDestination.appendingPathComponent("Data/data/data.000"), encoding:.utf8) == "archive bytes","Resume repairs a bad retained prefix before re-verifying")

        let swapped = try fixture("SwappedFileOriginal")
        let swappedParent = work.appendingPathComponent("SwappedTarget",isDirectory:true)
        try fm.createDirectory(at:swappedParent,withIntermediateDirectories:false)
        let swappedDestination = swappedParent.appendingPathComponent("Client")
        var swappedOnce = false
        try rejects("a staged file replaced by an internal link cannot bypass byte verification") {
            _ = try transfer.transfer(swapped,to:swappedDestination,cancellation:InstallCancellation(),progress:{value in
                if !swappedOnce,value.message == L("Checking copied client files…"),let retained = try? stage(in:swappedParent) {
                    swappedOnce = true
                    let item = retained.appendingPathComponent("client/Data/data/data.000")
                    try? fm.removeItem(at:item)
                    try? fm.createSymbolicLink(atPath:item.path,withDestinationPath:"../../.fixture")
                }
            })
        }
        try expect(!fm.fileExists(atPath:swappedDestination.path),"A file/link kind swap is never published")
        _ = try transfer.transfer(swapped,to:swappedDestination,cancellation:InstallCancellation(),progress:{_ in})
        try expect(try fm.attributesOfItem(atPath:swappedDestination.appendingPathComponent("Data/data/data.000").path)[.type] as? FileAttributeType == .typeRegular,"Resume replaces a stale staged link with a real verified file")

        let changed = try fixture("ChangedOriginal")
        var changedOnce = false
        try rejects("source edits during copying prevent publication") {
            _ = try transfer.transfer(changed,to:work.appendingPathComponent("ChangedTarget"),cancellation:InstallCancellation(),progress:{value in
                if !changedOnce,value.message == L("Copying the client. The original remains available…") {
                    changedOnce = true
                    try? Data("changed archive".utf8).write(to:changed.root.appendingPathComponent("Data/data/data.000"))
                }
            })
        }
        try expect(try String(contentsOf:changed.root.appendingPathComponent("Data/data/data.000"), encoding:.utf8) == "changed archive","Source-side changes are never undone")

        let publishing = try fixture("PublishingOriginal")
        let published = work.appendingPathComponent("PublishingTarget")
        var rejectPublished = true
        let publication = engine(inspection:{ root in
            if root.path == published.path,rejectPublished { throw LauncherFailure("Simulated crash after atomic publication") }
            return try inspect(root)
        })
        try rejects("publication can finish before the UI preference is saved") { _ = try publication.transfer(publishing,to:published,cancellation:InstallCancellation(),progress:{_ in}) }
        try expect(fm.fileExists(atPath:published.appendingPathComponent(".fixture").path),"A verified publication is retained after a late failure")
        rejectPublished = false
        let recovered = try publication.transfer(publishing,to:published,cancellation:InstallCancellation(),progress:{_ in})
        try expect(recovered.installation.root.path == published.path,"A late interrupted publication is verified and reused")
        try write("tampered",at:published.appendingPathComponent("Data/data/data.000"))
        try rejects("changed completed destination is not silently reused") { _ = try publication.transfer(publishing,to:published,cancellation:InstallCancellation(),progress:{_ in}) }

        let managedSource = try fixture("ManagedOriginal")
        let backing = work.appendingPathComponent("ExternalSSD",isDirectory:true)
        let mounted = work.appendingPathComponent("MountedGame",isDirectory:true)
        try fm.createDirectory(at:backing,withIntermediateDirectories:false)
        try fm.createDirectory(at:mounted,withIntermediateDirectories:false)
        let volumeUUID = UUID().uuidString
        var commands:[[String]] = []
        func plist(_ value: [String:Any]) throws -> Data { try PropertyListSerialization.data(fromPropertyList:value,format:.xml,options:0) }
        let managedVolume = APFSGameVolume(runner:{arguments in
            commands.append(arguments)
            switch arguments.first {
            case "create":
                try fm.createDirectory(atPath:arguments.last!,withIntermediateDirectories:false)
                return .init(status:0,output:Data())
            case "info": return .init(status:0,output:try plist(["images":[]]))
            case "attach": return .init(status:0,output:try plist(["system-entities":[["mount-point":mounted.path]]]))
            default: throw LauncherFailure("Unexpected image operation")
            }
        },inspectVolume:{url in
            .init(fileSystem:url.path.hasPrefix(mounted.path) ? "apfs":"exfat",supportsCloning:url.path.hasPrefix(mounted.path),uuid:volumeUUID)
        },availableBytes:{_ in 100_000_000_000},gameIsRunning:{false})
        var created:APFSGameVolume.Record?
        let managed = try engine(volume:managedVolume).transfer(managedSource,to:backing.appendingPathComponent("Client"),cancellation:InstallCancellation(),progress:{_ in},recordCreated:{created=$0})
        try expect(managed.record?.identifier == created?.identifier && managed.installation.root.path == mounted.appendingPathComponent("Client").path,"A non-cloning destination receives a fresh managed APFS image")
        try expect(commands.filter{$0.first=="create"}.count == 1 && !commands.contains{$0.first=="detach"},"Target creation never detaches or changes the source drive")
        try expect(fm.fileExists(atPath:managedSource.root.appendingPathComponent(".fixture").path),"Creating a managed target keeps the original client")
        let resumedManaged = try engine(volume:managedVolume).transfer(managedSource,to:backing.appendingPathComponent("Client"),targetRecord:managed.record,cancellation:InstallCancellation(),progress:{_ in})
        try expect(resumedManaged.record?.identifier == managed.record?.identifier && commands.filter{$0.first=="create"}.count == 1,"Saved target-image records resume without creating a replacement image")

        let fromImage = try engine(volume:managedVolume).transfer(managed.installation,to:mounted.appendingPathComponent("AnotherClient"),sourceRecord:managed.record,cancellation:InstallCancellation(),progress:{_ in})
        try expect(!fromImage.canTrashSource && fromImage.sourceRecord == managed.record,"A managed source image is retained because files outside its selected client were not copied")

        let huge = try fixture("HugeOriginal")
        let hugeFile = huge.root.appendingPathComponent("Data/data/huge")
        fm.createFile(atPath:hugeFile.path,contents:nil)
        let hugeHandle = try FileHandle(forWritingTo:hugeFile)
        try hugeHandle.truncate(atOffset:161 * 1024 * 1024 * 1024)
        try hugeHandle.close()
        let before = commands.count
        try rejects("a too-large client is rejected before image creation") { _ = try engine(volume:managedVolume).transfer(huge,to:backing.appendingPathComponent("Huge"),cancellation:InstallCancellation(),progress:{_ in}) }
        try expect(commands.count == before,"Capacity rejection does not create an unusable image")
        return checks
    }
}
