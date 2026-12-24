import Foundation
import Virtualization

enum Launch {
    case desktop
    case provision
}

struct Event: Identifiable {
    let id = UUID()
    let date = Date()
    let source: String
    let kind: String
    let target: String
    let result: String
}

final class Network {
    private var processes: [Process] = []
    private var handles: [FileHandle] = []
    private var devices: [Role: [VZNetworkDeviceConfiguration]] = [:]
    private var inside: FileHandle?
    private(set) var online = false
    var onState: ((Bool) -> Void)?
    var onFailure: (() -> Void)?
    var onEvents: (([Event]) -> Void)?

    static var adapters: [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var result = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let node = cursor {
            let item = node.pointee
            cursor = item.ifa_next
            guard item.ifa_addr?.pointee.sa_family == sa_family_t(AF_INET), item.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: item.ifa_name)
            if name.hasPrefix("en") { result.insert(name) }
        }
        return result.sorted()
    }

    func interfaces(for role: Role) -> [VZNetworkDeviceConfiguration] {
        devices[role] ?? []
    }

    // A resolver VM is disposable. It never has a desktop link or credentials.
    func prepareGateway(_ vpn: VPNConnection, adapter: String) throws {
        let wire = try connect(.gateway, mac: vpn.external)
        let destination = vpn.needsDNS ? "1.1.1.1:443" : vpn.endpoint
        try start("CageVPN", [adapter, destination], input: wire, label: vpn.needsDNS ? "DoH" : "Шлюз")
        if !vpn.needsDNS { inside = try connect(.gateway, mac: vpn.inside) }
    }

    @MainActor
    func startLink(mac: String) async throws {
        guard let inside else { throw CageError("Приватная сеть шлюза недоступна.") }
        self.inside = nil
        let work = try connect(.desktop, mac: mac)
        try start("CageLink", ["10808"], input: work, output: inside, label: "Рабочая")
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        while !online {
            guard processes.count == 2, processes.allSatisfy(\.isRunning) else {
                throw CageError("Сетевой модуль остановлен. Выход заблокирован.")
            }
            guard ContinuousClock.now < deadline else {
                throw CageError("Нет ответа от 1.1.1.1:53 через VPN. Проверьте профиль и доступ к DNS по TCP на сервере.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func connect(_ role: Role, mac: String?) throws -> FileHandle {
        guard let mac, let address = VZMACAddress(string: mac), address.isUnicastAddress else {
            throw CageError("Некорректный MAC-адрес.")
        }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else { throw POSIXError(.ENOTSOCK) }
        let ends = pair.map { FileHandle(fileDescriptor: $0, closeOnDealloc: true) }
        for fd in pair {
            var send: Int32 = 4096
            var receive: Int32 = 256 * 1024
            let length = socklen_t(MemoryLayout<Int32>.size)
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1,
                  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &send, length) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receive, length) == 0 else {
                throw CageError("Не удалось настроить приватный сетевой канал.")
            }
        }
        let device = VZVirtioNetworkDeviceConfiguration()
        device.macAddress = address
        device.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: ends[0])
        devices[role, default: []].append(device)
        handles.append(ends[0])
        return ends[1]
    }

    private func start(_ name: String, _ arguments: [String], input: FileHandle, output: FileHandle? = nil,
                       label: String) throws {
        defer { try? input.close(); try? output?.close() }
        guard let url = Bundle.main.url(forAuxiliaryExecutable: name) else {
            throw CageError("Не найден сетевой модуль \(name).")
        }
        let helper = Process()
        helper.executableURL = url
        helper.arguments = arguments
        helper.environment = ["GOMAXPROCS": "2"]
        helper.standardInput = input
        helper.standardOutput = output ?? FileHandle.nullDevice
        helper.terminationHandler = { [weak self] process in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.processes.contains(where: { $0 === process }) else { return }
                self.onFailure?()
            }
        }
        let pipe = Pipe()
        helper.standardError = pipe
        try helper.run()
        let input = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = Data()
            // Read a single pipe chunk per syscall. A short VPN state record
            // must reach the launch gate without waiting for another log line.
            var chunk = [UInt8](repeating: 0, count: 32768)
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(input.fileDescriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk.prefix(count))
                var batch = [Event]()
                while let end = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: end)
                    defer { buffer.removeSubrange(...end) }
                    guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: String],
                          let kind = event["Kind"], let target = event["Target"], let result = event["Result"] else { continue }
                    batch.append(Event(source: label, kind: kind, target: target, result: result))
                }
                if buffer.count > 65536 { buffer.removeAll() }
                if !batch.isEmpty {
                    DispatchQueue.main.async { [weak self, batch] in
                        guard let self, self.processes.contains(where: { $0 === helper }) else { return }
                        if name == "CageLink", let state = batch.last(where: { $0.kind == "VPN" }) {
                            self.online = state.result == "online"
                            self.onState?(self.online)
                        }
                        self.onEvents?(batch)
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.processes.contains(where: { $0 === helper }) else { return }
                self.onFailure?()
            }
        }
        processes.append(helper)
    }

    func close() {
        onFailure = nil
        onEvents = nil
        onState = nil
        online = false
        inside = nil
        for process in processes where process.isRunning { process.terminate() }
        processes.removeAll()
        devices.removeAll()
        handles.removeAll()
    }

    deinit { close() }
}
