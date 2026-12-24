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
    private var resolver: (process: Process, wire: FileHandle, adapter: String)?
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

    func prepare(_ profile: Profile, launch: Launch, info: MachineInfo, vpn: VPNConnection?) throws {
        guard launch == .desktop else { return }
        switch profile.mode {
        case .offline: return
        case .direct:
            try start("CageUplink", ["direct"], input: connect(.desktop, mac: info.mac))
        case .protected:
            guard let vpn else { throw CageError("Выберите профиль VPN.") }
            let wire = try connect(.gateway, mac: vpn.external)
            if vpn.needsDNS {
                // The two restricted helpers never share a live session. Retain the
                // NIC while switching processes, not the resolver's TCP sockets.
                let fd = fcntl(wire.fileDescriptor, F_DUPFD_CLOEXEC, 3)
                guard fd >= 0 else { throw CageError("Не удалось подготовить канал DNS.") }
                let process = try start("CageVPN", [profile.adapter, "1.1.1.1:443"],
                                        input: FileHandle(fileDescriptor: fd, closeOnDealloc: true), label: "DoH")
                resolver = (process, wire, profile.adapter)
            } else {
                try start("CageVPN", [profile.adapter, vpn.endpoint], input: wire)
            }
            let work = try connect(.desktop, mac: info.mac)
            let inside = try connect(.gateway, mac: vpn.inside)
            try start("CageLink", ["10808"], input: work, output: inside)
        }
    }

    @MainActor
    func pinVPN(to endpoint: String) async throws {
        guard let resolver, resolver.process.isRunning else { throw CageError("Канал DNS недоступен.") }
        processes.removeAll { $0 === resolver.process }
        resolver.process.terminate()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while resolver.process.isRunning {
            guard ContinuousClock.now < deadline else { throw CageError("Не удалось закрыть канал DNS.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard self.resolver?.process === resolver.process else { throw CageError("Запуск шлюза отменён.") }
        self.resolver = nil
        try start("CageVPN", [resolver.adapter, endpoint], input: resolver.wire)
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

    @discardableResult
    private func start(_ name: String, _ arguments: [String], input: FileHandle, output: FileHandle? = nil,
                       label: String? = nil) throws -> Process {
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
        let label = label ?? (name == "CageLink" ? "Рабочая" : name == "CageVPN" ? "Шлюз" : "Выход")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = Data()
            while let data = try? input.read(upToCount: 32768), !data.isEmpty {
                buffer.append(data)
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
                    DispatchQueue.main.async { [weak self, batch] in self?.onEvents?(batch) }
                }
            }
        }
        processes.append(helper)
        return helper
    }

    func close() {
        onFailure = nil
        onEvents = nil
        resolver = nil
        for process in processes where process.isRunning { process.terminate() }
        processes.removeAll()
        devices.removeAll()
        handles.removeAll()
    }

    deinit { close() }
}
