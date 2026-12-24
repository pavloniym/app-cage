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
    case offline, protected

    init(from decoder: Decoder) throws {
        // Old "direct" profiles and unknown modes never acquire an adapter.
        let value = try decoder.singleValueContainer().decode(String.self)
        self = NetworkMode(rawValue: value) ?? .offline
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .offline: return "Без сети"
        case .protected: return "Через VPN"
        }
    }
    var icon: String {
        switch self {
        case .offline: return "wifi.slash"
        case .protected: return "lock.shield"
        }
    }
}

struct Folder: Codable, Identifiable, Equatable {
    let id: UUID
    let url: URL
    var readOnly = true
    var alias: String?
    static let mount = "/Volumes/My Shared Files"
    var name: String { alias ?? url.lastPathComponent }
    var guestPath: String { Self.mount + "/" + name }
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
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: path), fm.isExecutableFile(atPath: path),
              readOnly || fm.isWritableFile(atPath: path) else {
            throw CageError("У App Cage нет запрошенного доступа к папке. Проверьте права на Mac.\n\(path)")
        }
        let home = fm.homeDirectoryForCurrentUser
        let protected = storage + [Profile.library, Bundle.main.bundleURL, home.appendingPathComponent("Library/Keychains"),
                                   home.appendingPathComponent(".ssh"), home.appendingPathComponent(".gnupg")]
        guard path != "/", path != home.path, !protected.contains(where: { overlaps($0) }) else {
            throw CageError("Выберите отдельную рабочую папку без App Cage, дисков VM и хранилищ ключей.")
        }
    }

    func overlaps(_ other: URL) -> Bool {
        func normalized(_ url: URL) -> String {
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            let prefix = "/system/volumes/data"
            if path == prefix { return "/" }
            return path.hasPrefix(prefix + "/") ? String(path.dropFirst(prefix.count)) : path
        }
        let a = normalized(url), b = normalized(other)
        return a == "/" || b == "/" || a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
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
    var integration = false
    // Older profiles have no selection. Never implicitly publish the guest catalog.
    var coherenceApps: [GuestApp]?
    var selectedApps: [GuestApp] { coherenceApps ?? [] }
    var folders: [Folder] = []

    var root: URL { location.appendingPathComponent(id.uuidString, isDirectory: true) }
    var sleepFile: URL { directory(.desktop).appendingPathComponent("Sleep.vzvmsave") }
    var sleeping: Bool { FileManager.default.fileExists(atPath: sleepFile.path) }
    func directory(_ role: Role) -> URL { root.appendingPathComponent(role.rawValue, isDirectory: true) }
    func installed(_ role: Role) -> Bool {
        FileManager.default.fileExists(atPath: directory(role).appendingPathComponent("Machine.json").path)
    }

    func shares(protecting storage: [URL]) throws -> [String: VZSharedDirectory] {
        var result: [String: VZSharedDirectory] = [:]
        for folder in folders {
            try folder.validate(protecting: storage)
            let name = folder.name
            guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
                  name.utf8.count <= 255, name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !result.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw CageError("Укажите уникальное имя папки без начальной точки, двоеточия или косой черты.")
            }
            try VZMultipleDirectoryShare.validateName(name)
            guard !folders.contains(where: { $0.id != folder.id && folder.overlaps($0.url) }) else {
                throw CageError("Нельзя одновременно подключить папку и её подкаталог или дважды выбрать одну папку.")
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
