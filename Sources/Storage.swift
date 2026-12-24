import Foundation
import Virtualization

struct SystemBase: Identifiable {
    let directory: URL
    let build: String
    let capacity: Int
    var id: String { directory.lastPathComponent }

    static func folder(_ location: URL) -> URL {
        location.appendingPathComponent(".AppCage-Bases", isDirectory: true)
    }

    static func discover(_ profile: Profile) -> [Self] {
        let root = folder(profile.location)
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> Self? in
            guard !url.lastPathComponent.hasPrefix("."), let info = try? MachineInfo.read(url),
                  let base = try? SystemBase(profile: profile, build: info.version),
                  url.lastPathComponent == base.id, base.usable else { return nil }
            return base
        }.sorted { $0.build.localizedStandardCompare($1.build) == .orderedDescending }
    }

    init(profile: Profile, build: String) throws {
        guard !build.isEmpty, build.allSatisfy({ $0.isLetter || $0.isNumber }),
              (48...512).contains(profile.disk) else { throw CageError("Неверные параметры базового диска.") }
        self.build = build
        capacity = profile.disk
        directory = Self.folder(profile.location).appendingPathComponent("\(build)-\(capacity)GiB", isDirectory: true)
    }

    var usable: Bool {
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path,
              let info = try? MachineInfo.read(directory), info.version == build,
              VZMacHardwareModel(dataRepresentation: info.model)?.isSupported == true else { return false }
        for file in ["Disk.raw", "Auxiliary.bin", "Machine.json"] {
            let path = directory.appendingPathComponent(file).path
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  attrs[.type] as? FileAttributeType == .typeRegular else { return false }
            if file == "Disk.raw", (attrs[.size] as? NSNumber)?.uint64Value != UInt64(capacity) << 30 { return false }
        }
        return true
    }

    // Only the unopened post-install image is eligible as a clone source. Never
    // use a configured desktop (login keychain, personal files, VPN secrets).
    func provision(_ profile: Profile) throws {
        guard usable, capacity == profile.disk else { throw CageError("База не подходит этому контейнеру.") }
        let fm = FileManager.default
        let staging = profile.root.appendingPathComponent(".Clone-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        for name in ["Disk.raw", "Auxiliary.bin"] {
            let source = directory.appendingPathComponent(name)
            let target = staging.appendingPathComponent(name)
            guard clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
                let message = String(cString: strerror(errno))
                throw CageError("Не удалось создать APFS-клон. \(message)")
            }
        }
        let base = try MachineInfo.read(directory)
        let fresh = MachineInfo(model: base.model, baseID: id, minCPU: base.minCPU,
                                minMemory: base.minMemory, version: base.version)
        try JSONEncoder().encode(fresh).write(to: staging.appendingPathComponent("Machine.json"), options: .atomic)
        try fm.moveItem(at: staging, to: profile.directory(.desktop))
    }
}

struct DiskUsage {
    var allocated: Int64 = 0
    var exclusive: Int64? = 0

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // APFS reports the bytes that are not pinned by snapshots or other clones.
    // The returned attribute buffer uses four-byte packing after the length.
    private static func privateSize(_ url: URL) -> Int64? {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.forkattr = UInt32(ATTR_CMNEXT_PRIVATESIZE)
        var bytes = [UInt8](repeating: 0, count: 12)
        let flags = UInt32(FSOPT_ATTR_CMN_EXTENDED) | UInt32(FSOPT_NOFOLLOW)
        let result = bytes.withUnsafeMutableBytes { getattrlist(url.path, &attrs, $0.baseAddress, $0.count, flags) }
        guard result == 0 else { return nil }
        return bytes.withUnsafeBytes { buffer in
            guard buffer.loadUnaligned(as: UInt32.self) == 12 else { return nil }
            let size = buffer.loadUnaligned(fromByteOffset: 4, as: Int64.self)
            return size < 0 ? nil : size
        }
    }

    static func measure(_ directory: URL, includeExclusive: Bool = true) -> DiskUsage? {
        var failed = false
        guard let items = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                         errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var result = DiskUsage(exclusive: includeExclusive ? 0 : nil)
        for case let url as URL in items {
            if Task.isCancelled { return nil }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            result.allocated += info.st_blocks * 512
            if let total = result.exclusive, let size = privateSize(url) {
                result.exclusive = total + size
            } else { result.exclusive = nil }
        }
        return failed ? nil : result
    }
}

// APFS private-size accounting can be expensive on a large, fragmented clone.
// Collect a consistent display snapshot away from the SwiftUI render path.
struct StorageSnapshot {
    let measuredAt = Date()
    let info: MachineInfo?
    let bases: [SystemBase]
    let usage: DiskUsage?
    let baseUsage: DiskUsage?
    let legacyUsage: DiskUsage?
    let available: Int?

    init(_ profile: Profile) {
        info = try? MachineInfo.read(profile.directory(.desktop))
        bases = info == nil ? SystemBase.discover(profile) : []
        available = try? profile.location.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        usage = DiskUsage.measure(profile.root)
        if let info, let base = try? SystemBase(profile: profile, build: info.version),
           base.id == info.baseID, !Task.isCancelled {
            baseUsage = DiskUsage.measure(base.directory, includeExclusive: false)
        } else { baseUsage = nil }
        legacyUsage = profile.installed(.gateway) ? DiskUsage.measure(profile.directory(.gateway), includeExclusive: false) : nil
    }
}
