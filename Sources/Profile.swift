import Foundation
import Virtualization

struct CageError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Role: String, Codable, CaseIterable, Identifiable {
    case desktop, gateway
    var id: String { rawValue }
    var title: String { self == .desktop ? "Рабочая macOS" : "Шлюз Linux" }
    var icon: String { self == .desktop ? "desktopcomputer" : "network" }
}

enum NetworkMode: String, Codable, CaseIterable, Identifiable {
    case offline, protected, direct
    var id: String { rawValue }
    var title: String {
        switch self {
        case .offline: return "Без сети"
        case .protected: return "Через VPN"
        case .direct: return "Напрямую"
        }
    }
    var icon: String {
        switch self {
        case .offline: return "wifi.slash"
        case .protected: return "lock.shield"
        case .direct: return "globe"
        }
    }
}

struct Folder: Codable, Identifiable, Equatable {
    let id: UUID
    let url: URL
    var readOnly = true
    let inode: UInt64
    let volume: UInt64

    init(_ selected: URL) throws {
        id = UUID()
        url = selected.resolvingSymlinksInPath().standardizedFileURL
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              let node = attrs[.systemFileNumber] as? NSNumber,
              let disk = attrs[.systemNumber] as? NSNumber else {
            throw CageError("Не удалось идентифицировать папку.")
        }
        inode = node.uint64Value
        volume = disk.uint64Value
    }

    func validate(protecting storage: [URL]) throws {
        let current = try Folder(url)
        let path = url.path
        guard current.url.path == url.path, current.inode == inode, current.volume == volume else {
            throw CageError("Папка была заменена или перемещена. Выберите её заново.\n\(path)")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let protected = storage + [Profile.library, Bundle.main.bundleURL, home.appendingPathComponent("Library/Keychains"),
                                   home.appendingPathComponent(".ssh"), home.appendingPathComponent(".gnupg")]
        guard path != "/", path != home.path, !protected.contains(where: {
            let other = $0.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            let chosen = path.lowercased()
            return other == chosen || other.hasPrefix(chosen + "/") || chosen.hasPrefix(other + "/")
        }) else { throw CageError("Выберите отдельную рабочую папку без App Cage, дисков VM и хранилищ ключей.") }
    }
}

struct Profile: Codable, Identifiable, Equatable {
    static let library = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("App Cage", isDirectory: true)
    static let defaultLocation = library.appendingPathComponent("Machines", isDirectory: true)
    static let locales = ["en_US", "en_GB", "ru_RU", "de_DE", "fr_FR", "es_ES", "it_IT", "pl_PL", "pt_BR",
                          "nl_NL", "uk_UA", "tr_TR", "ja_JP", "ko_KR", "zh_CN", "zh_TW", "ar_SA", "sv_SE", "he_IL"]

    var id = UUID()
    var name = ""
    var location = defaultLocation
    var language = "en_US"
    var timeZone = "UTC"
    var cores = 4
    var ram = 8
    var disk = 64
    var mode: NetworkMode = .offline
    var vpn: VPNCollection?
    var adapter = ""
    var applications: [URL] = []
    var autostart = false
    var integration = false
    var folders: [Folder] = []

    var root: URL { location.appendingPathComponent(id.uuidString, isDirectory: true) }
    func directory(_ role: Role) -> URL { root.appendingPathComponent(role.rawValue, isDirectory: true) }
    func installed(_ role: Role) -> Bool {
        FileManager.default.fileExists(atPath: directory(role).appendingPathComponent("Machine.json").path)
    }

    func shares(protecting storage: [URL]) throws -> [String: VZSharedDirectory] {
        var result: [String: VZSharedDirectory] = [:]
        for folder in folders {
            try folder.validate(protecting: storage)
            let name = folder.url.lastPathComponent
            guard !name.hasPrefix("."), !result.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }),
                  !folders.contains(where: { $0.url.path.hasPrefix(folder.url.path + "/") }) else {
                throw CageError("Выберите непересекающиеся папки с уникальными именами без точки в начале.")
            }
            result[name] = VZSharedDirectory(url: folder.url, readOnly: folder.readOnly)
        }
        return result
    }
}

struct MachineInfo: Codable {
    var model: Data
    var identity = VZMacMachineIdentifier().dataRepresentation
    var mac = VZMACAddress.randomLocallyAdministered().string
    var baseID: String?
    var minCPU: Int
    var minMemory: UInt64
    var version: String

    static func read(_ dir: URL) throws -> MachineInfo {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: dir.appendingPathComponent("Machine.json")))
    }
}
