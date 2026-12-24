import AppKit
import Virtualization

private final class Channel: @unchecked Sendable {
    let connection: VZVirtioSocketConnection
    let wire: Wire
    private let queue = DispatchQueue(label: "local.cage.bridge", qos: .userInitiated)

    init(_ connection: VZVirtioSocketConnection) {
        self.connection = connection
        wire = Wire(connection.fileDescriptor)
    }

    func close() { shutdown(wire.fd, SHUT_RDWR) }

    func send(_ request: Request, savingTo destination: URL?) async throws -> Response {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    // Bound interactive requests independently of long transfers and ZIP preparation.
                    var timeout = timeval(tv_sec: destination == nil ? 12 : 300, tv_usec: 0)
                    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
                        setsockopt(wire.fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    }
                    try wire.send(request)
                    let reply: Response = try wire.receive()
                    if let length = reply.length {
                        guard let destination, length >= 0, length <= 128 * 1024 * 1024 * 1024 else { throw Wire.Failure.invalid }
                        try save(length, to: destination)
                    } else if destination != nil && reply.error == nil { throw Wire.Failure.invalid }
                    continuation.resume(returning: reply)
                } catch {
                    close()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func save(_ length: Int64, to url: URL) throws {
        let fm = FileManager.default
        let capacity = try url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let available = capacity.volumeAvailableCapacity, length > Int64(available) { throw CocoaError(.fileWriteOutOfSpace) }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".cage-" + UUID().uuidString)
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { try? fm.removeItem(at: tmp) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var remaining = length
        while remaining > 0 {
            let bytes = try wire.read(Int(min(remaining, 256 * 1024)))
            try handle.write(contentsOf: bytes)
            remaining -= Int64(bytes.count)
        }
        try handle.close()
        if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: tmp) }
        else { try fm.moveItem(at: tmp, to: url) }
    }
}

@MainActor
final class Bridge: NSObject, ObservableObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private var device: VZVirtioSocketDevice?
    private var channel: Channel?
    private var windows: [String: AppWindow] = [:]
    private var allowed = Set<String>()
    private(set) var catalog: [GuestApp]?
    @Published var connected = false
    @Published var busy = false
    @Published var path = ""
    @Published var writers: [Writer] = []
    @Published var entries: [Entry] = []
    @Published var message: String?

    func attach(_ vm: VZVirtualMachine, apps: [GuestApp]) {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return }
        select(apps)
        self.device = device
        listener.delegate = self
        device.setSocketListener(listener, forPort: servicePort)
    }

    func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        guard device === socketDevice, channel == nil else { return false }
        channel = Channel(connection)
        connected = true
        return true
    }

    func detach() {
        device?.removeSocketListener(forPort: servicePort)
        device = nil
        allowed.removeAll()
        reset()
    }

    private func reset() {
        channel?.close()
        channel = nil
        catalog = nil
        connected = false
        busy = false
        path = ""
        writers = []
        entries = []
        message = nil
        let old = windows
        windows = [:]
        for window in old.values { window.close() }
    }

    func request(_ action: Request.Action, _ path: String, savingTo url: URL? = nil) async throws -> Response {
        if action == .open || action == .bounds {
            guard allowed.contains(path) else { throw CageError("Программа не выбрана для Coherence.") }
        }
        guard let channel else { throw Wire.Failure.closed }
        let reply: Response
        do {
            reply = try await channel.send(Request(action: action, path: path), savingTo: url)
        } catch {
            if self.channel === channel { reset() }
            throw error
        }
        guard self.channel === channel else { throw Wire.Failure.closed }
        if let error = reply.error { throw CageError(String(error.prefix(400))) }
        return reply
    }

    func browse(_ directory: String) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let reply = try await request(.browse, directory)
                path = reply.path ?? ""
                entries = reply.entries ?? []
            } catch { message = error.localizedDescription }
        }
    }

    func snapshot() {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { writers = try await request(.writers, "").writers ?? [] }
            catch { message = error.localizedDescription }
        }
    }

    func export(_ entry: Entry) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name + (entry.folder ? ".zip" : "")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        message = entry.folder ? "Архивация и выгрузка…" : "Выгрузка…"
        Task {
            defer { busy = false }
            do {
                _ = try await request(entry.folder ? .archive : .download, entry.path, savingTo: url)
                message = "Сохранено в \(url.path)"
            } catch { message = error.localizedDescription }
        }
    }

    func applications(refresh: Bool) async throws -> [GuestApp] {
        guard connected else { throw Wire.Failure.closed }
        if !refresh, let catalog { return catalog }
        guard !busy else { throw CageError("Дождитесь завершения операции с файлами.") }
        busy = true
        let current = channel
        defer { if channel === current { busy = false } }
        guard let apps = try await request(.catalog, "").apps else { throw Wire.Failure.invalid }
        var seen = Set<String>()
        let list = apps.filter {
            !$0.name.isEmpty && $0.name.utf8.count <= 1024 && $0.path.utf8.count <= 4096 &&
            $0.path.hasPrefix("/") && $0.path.lowercased().hasSuffix(".app") && seen.insert($0.path).inserted
        }
        catalog = list
        return list
    }

    func select(_ apps: [GuestApp]) {
        allowed = Set(apps.map(\.path))
        for path in Set(windows.keys).subtracting(allowed) {
            windows.removeValue(forKey: path)?.close()
        }
    }

    func show(_ app: GuestApp, on vm: VZVirtualMachine, container: String) {
        guard connected, !busy, allowed.contains(app.path), vm.state == .running else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let existing = windows[app.path] { existing.window?.makeKeyAndOrderFront(nil); return }
        let controller = AppWindow(app: app, container: container, vm: vm, bridge: self)
        controller.onClose = { [weak self] in self?.windows[app.path] = nil }
        windows[app.path] = controller
        controller.showWindow(nil)
    }
}
