import Foundation
import Darwin

/// Some external filesystems return zero for the important-usage estimate even
/// when ordinary capacity and statfs report free blocks. Sample the destination
/// itself and preserve unknown separately from a known full volume.
enum VolumeCapacity {
    typealias ResourceSample = (important: Int64?, available: Int64?)

    static func availableBytes(at url: URL,
                              readResourceValues: (URL) throws -> ResourceSample = resourceValues,
                              readFilesystemFreeBytes: (URL) throws -> Int64? = filesystemFreeBytes) -> Int64? {
        guard url.isFileURL else { return nil }
        let resource = try? readResourceValues(url)
        let filesystem = try? readFilesystemFreeBytes(url)
        return resolve(important: resource?.important, available: resource?.available, filesystem: filesystem ?? nil)
    }

    static func resolve(important: Int64?, available: Int64?, filesystem: Int64?) -> Int64? {
        [important, available, filesystem].compactMap { $0 }.filter { $0 >= 0 }.max()
    }

    static func resourceValues(at url: URL) throws -> ResourceSample {
        // URL can cache resource values; reconstruct it for each new sample.
        let fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        let values = try fresh.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return (values.volumeAvailableCapacityForImportantUsage, values.volumeAvailableCapacity.map(Int64.init))
    }

    static func filesystemFreeBytes(at url: URL) throws -> Int64? {
        var value = statfs()
        guard statfs(url.path, &value) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // f_bavail measures blocks available to this user, including on exFAT
        // and mounted APFS images. Avoid overflow from malformed mount values.
        guard value.f_bsize > 0 else { return nil }
        let result = UInt64(value.f_bavail).multipliedReportingOverflow(by: UInt64(value.f_bsize))
        guard !result.overflow, result.partialValue <= UInt64(Int64.max) else { return nil }
        return Int64(result.partialValue)
    }
}
