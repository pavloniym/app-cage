import Foundation
import Virtualization

/// One ephemeral Linux VM per protected session. Neither the profile nor the
/// bootstrap packet is included in the initrd, VM command line or launch args.
@MainActor
final class Router: NSObject, @preconcurrency VZVirtualMachineDelegate {
    private let input = Pipe()
    private let output = Pipe()
    private var vm: VZVirtualMachine?
    private var buffer = Data()
    private var booted = false
    private var resolvedIP: String?
    private var ready = false
    private var failure: String?
    var onFailure: (() -> Void)?

    static func resolve(_ connection: VPNConnection, adapter: String) async throws -> String {
        guard connection.needsDNS else { return connection.server }
        let network = Network()
        let router = Router()
        defer { network.close(); router.close() }
        try network.prepareGateway(connection, adapter: adapter)
        try await router.start(connection: connection, network: network)
        guard let ip = router.resolvedIP, VPNConnection.publicIPv4(ip) else {
            throw CageError("Не удалось определить публичный IPv4 сервера.")
        }
        return ip
    }

    func start(connection: VPNConnection, network: Network) async throws {
        let interfaces = network.interfaces(for: .gateway)
        guard interfaces.count == (connection.needsDNS ? 1 : 2),
              let kernel = Bundle.main.url(forResource: "Image", withExtension: nil, subdirectory: "Router"),
              let ramdisk = Bundle.main.url(forResource: "initrd", withExtension: "gz", subdirectory: "Router") else {
            throw CageError("Не хватает компонентов Linux-шлюза. Проверьте пакет App Cage.")
        }
        let loader = VZLinuxBootLoader(kernelURL: kernel)
        loader.initialRamdiskURL = ramdisk
        loader.commandLine = "console=hvc0 quiet loglevel=0 rdinit=/init panic=0 ipv6.disable=1"
        let config = VZVirtualMachineConfiguration()
        config.bootLoader = loader
        config.cpuCount = max(1, VZVirtualMachineConfiguration.minimumAllowedCPUCount)
        config.memorySize = max(512 << 20, VZVirtualMachineConfiguration.minimumAllowedMemorySize)
        config.networkDevices = interfaces
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: input.fileHandleForReading,
                                                              fileHandleForWriting: output.fileHandleForWriting)
        config.serialPorts = [console]
        try config.validate()
        let vm = VZVirtualMachine(configuration: config)
        self.vm = vm
        vm.delegate = self
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { [weak self] in self?.receive(data) }
        }
        try await vm.start()
        var sent = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while !ready && resolvedIP == nil {
            if let failure { throw CageError(failure) }
            guard ContinuousClock.now < deadline, self.vm === vm else {
                throw CageError("Шлюз не ответил за 45 секунд.")
            }
            if booted && !sent {
                try input.fileHandleForWriting.write(contentsOf: connection.bootstrap())
                sent = true
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let expected = connection.needsDNS ? (resolvedIP != nil && !ready) : (ready && resolvedIP == nil)
        guard sent, failure == nil, expected else {
            throw CageError(failure ?? "Ошибка загрузки шлюза.")
        }
    }

    private func receive(_ data: Data) {
        guard vm != nil else { return }
        guard !data.isEmpty else { fail("Шлюз закрыл служебный канал."); return }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeSubrange(...end)
            switch line {
            case "CAGE BOOT": booted = true
            case "CAGE READY": ready = true
            case let message where message.hasPrefix("CAGE RESOLVED "):
                guard booted, resolvedIP == nil else { fail("Неожиданный ответ Linux-шлюза."); return }
                resolvedIP = String(message.dropFirst("CAGE RESOLVED ".count))
            case "CAGE ERROR dns":
                fail("Linux-шлюз не получил публичный IPv4 через DNS-over-HTTPS. Проверьте домен и доступ к 1.1.1.1:443 или укажите IPv4 вручную.")
            case "CAGE ERROR xray", "CAGE ERROR listener", "CAGE ERROR config":
                fail("Xray не открыл прокси. Проверьте настройки выбранного профиля VPN.")
            default:
                if line.hasPrefix("CAGE ERROR") { fail("Сбой инициализации Linux-шлюза.") }
            }
        }
        if buffer.count > 8192 { buffer.removeAll() }
    }

    private func fail(_ message: String) {
        guard failure == nil, vm != nil else { return }
        failure = message
        if ready { onFailure?() }
    }

    func close() {
        onFailure = nil
        output.fileHandleForReading.readabilityHandler = nil
        guard let vm else { return }
        self.vm = nil
        vm.delegate = nil
        if vm.canStop {
            Task { try? await vm.stop() }
        }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) { fail("Linux-шлюз выключен.") }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { fail("Linux-шлюз остановлен.") }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice,
                        attachmentWasDisconnectedWithError error: Error) { fail("Сетевой канал шлюза отключён.") }
}
