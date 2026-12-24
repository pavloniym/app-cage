import Foundation

let servicePort: UInt32 = 36115

struct Entry: Codable, Identifiable {
    let path: String
    let folder: Bool
    let size: Int64
    let modified: Date?
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

struct Writer: Codable, Identifiable {
    let pid: String
    let command: String
    let path: String
    var id: String { pid + ":" + path }
}

struct GuestApp: Codable, Identifiable, Hashable {
    let path: String
    let name: String
    var id: String { path }
}

struct Request: Codable {
    enum Action: String, Codable { case browse, download, archive, catalog, open, bounds, writers }
    let action: Action
    let path: String
}

struct Response: Codable {
    var error: String?
    var path: String?
    var entries: [Entry]?
    var writers: [Writer]?
    var length: Int64?
    var apps: [GuestApp]?
    var frame: CGRect?
    var screen: CGSize?
}

// Only a length-prefixed reply to a local request can be consumed.
// The guest never specifies a local filename, executable or URL to open.
struct Wire {
    let fd: Int32
    static let maxData = 4 * 1024 * 1024

    enum Failure: Error, LocalizedError {
        case closed, invalid
        var errorDescription: String? {
            self == .closed ? "Связь с гостевой системой прервана." : "Недопустимый размер ответа гостевой системы."
        }
    }

    init(_ fd: Int32) {
        self.fd = fd
        var flag: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
    }

    func read(_ count: Int) throws -> Data {
        guard count >= 0, count <= Self.maxData else { throw Failure.invalid }
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < count {
                let received = Darwin.read(fd, bytes.baseAddress! + offset, count - offset)
                if received < 0 && errno == EINTR { continue }
                guard received > 0 else { throw Failure.closed }
                offset += received
            }
        }
        return result
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, bytes.baseAddress! + offset, data.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure.closed }
                offset += n
            }
        }
    }

    func send<T: Encodable>(_ value: T) throws {
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= Self.maxData else { throw Failure.invalid }
        var prefix = UInt32(bytes.count).bigEndian
        try write(Data(bytes: &prefix, count: 4))
        try write(bytes)
    }

    func receive<T: Decodable>() throws -> T {
        let count = try read(4).reduce(0) { ($0 << 8) | Int($1) }
        return try JSONDecoder().decode(T.self, from: read(count))
    }
}
