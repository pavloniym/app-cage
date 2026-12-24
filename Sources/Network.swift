import Foundation
import SystemConfiguration
import Virtualization

enum Launch {
    case desktop
    case provision
    case coherence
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
    private(set) var uplink = ""
    private(set) var online = false
    var onState: ((Bool) -> Void)?
    var onFailure: (() -> Void)?
    var onEvents: (@Sendable ([Event]) -> Void)?

    static var adapters: [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var result = Set<String>()
        let required = UInt32(IFF_UP | IFF_RUNNING)
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let node = cursor {
            let item = node.pointee
            cursor = item.ifa_next
            guard let address = item.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  item.ifa_flags & required == required,
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en"), Int(name.dropFirst(2)) != nil else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            if ip != 0 && ip >> 16 != 0xa9fe { result.insert(name) }
        }
        return result.sorted()
    }

    // The route to the VPN server can itself point into a host VPN. Select
    // the underlying IPv4 service before starting either gateway process.
    private static func resolveAdapter(_ requested: String) throws -> String {
        let available = Set(adapters)
        if !requested.isEmpty {
            guard available.contains(requested) else {
                throw CageError("Интерфейс \(requested) недоступен. Проверьте подключение или выберите другой интерфейс в настройках сети.")
            }
            return requested
        }

        guard let store = SCDynamicStoreCreate(nil, "App Cage" as CFString, nil, nil) else {
            throw CageError("Не удалось прочитать настройки сети macOS.")
        }
        func values(_ key: CFString) -> [String: Any] {
            SCDynamicStoreCopyValue(store, key) as? [String: Any] ?? [:]
        }
        let state = values(SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, kSCEntNetIPv4))
        if let primary = state[kSCDynamicStorePropNetPrimaryInterface as String] as? String, available.contains(primary) {
            return primary
        }

        // A full-tunnel VPN may advertise utun as the primary service.
        // Respect macOS service order instead of guessing that en0 is Wi-Fi.
        let setup = values(SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainSetup, kSCEntNetIPv4))
        for id in setup[kSCPropNetServiceOrder as String] as? [String] ?? [] {
            let key = SCDynamicStoreKeyCreateNetworkServiceEntity(nil, kSCDynamicStoreDomainState, id as CFString, kSCEntNetIPv4)
            let service = values(key)
            if let name = service[kSCPropInterfaceName as String] as? String, available.contains(name),
               let router = service[kSCPropNetIPv4Router as String] as? String, !router.isEmpty {
                return name
            }
        }
        throw CageError("Нет подключения Wi-Fi или Ethernet с IPv4. Сеть контейнера заблокирована.")
    }

    func interfaces(for role: Role) -> [VZNetworkDeviceConfiguration] {
        devices[role] ?? []
    }

    // A resolver VM is disposable. It never has a desktop link or credentials.
    func prepareGateway(_ vpn: VPNConnection, adapter: String) throws {
        uplink = try Self.resolveAdapter(adapter)
        let wire = try connect(.gateway, mac: vpn.external)
        let destination = vpn.needsDNS ? "1.1.1.1:443" : vpn.endpoint
        try start("CageVPN", [uplink, destination], input: wire, label: vpn.needsDNS ? "DoH" : "Шлюз")
        onEvents?([Event(source: "Шлюз", kind: "Канал", target: uplink, result: "selected")])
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
                throw CageError("Туннель через \(uplink) не прошёл проверку. Проверьте доступность VPN-сервера, параметры профиля и доступ к 1.1.1.1:53 по TCP через VPN.")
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
        let record = onEvents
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
                // Never throttle the VPN gate together with diagnostic output.
                if name == "CageLink", let state = batch.last(where: { $0.kind == "VPN" }) {
                    let online = state.result == "online"
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.processes.contains(where: { $0 === helper }) else { return }
                        guard self.online != online else { return }
                        self.online = online
                        self.onState?(online)
                    }
                }
                if !batch.isEmpty { record?(batch) }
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
