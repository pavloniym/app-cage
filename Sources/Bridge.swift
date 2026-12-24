import AppKit
import Virtualization

private final class Channel: @unchecked Sendable {
    let connection: VZVirtioSocketConnection
    let wire: Wire
    private let queue = DispatchQueue(label: "local.cage.bridge", qos: .userInitiated)

    init(_ connection: VZVirtioSocketConnection) {
        self.connection = connection
        wire = Wire(connection.fileDescriptor)
        var timeout = timeval(tv_sec: 300, tv_usec: 0)
        setsockopt(wire.fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    func close() { shutdown(wire.fd, SHUT_RDWR) }

    func send(_ request: Request, savingTo destination: URL?) async throws -> Response {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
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
    @Published var connected = false
    @Published var busy = false
    @Published var path = ""
    @Published var writers: [Writer] = []
    @Published var entries: [Entry] = []
    @Published var message: String?

    func attach(_ vm: VZVirtualMachine) {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return }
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
        reset()
    }

    private func reset() {
        channel?.close()
        channel = nil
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

    func show(_ file: URL, on vm: VZVirtualMachine) {
        let name = file.lastPathComponent
        if let existing = windows[name] { existing.window?.makeKeyAndOrderFront(nil); return }
        let controller = AppWindow(name: name, vm: vm, bridge: self)
        controller.onClose = { [weak self] in self?.windows[name] = nil }
        windows[name] = controller
        controller.showWindow(nil)
    }
}

// Focus mode uses Apple's VM view for every pixel and input event.
// Only guest window geometry crosses the optional control socket.
@MainActor
final class AppWindow: NSWindowController, NSWindowDelegate {
    let view = VZVirtualMachineView()
    weak var bridge: Bridge?
    let name: String
    var onClose: (() -> Void)?
    private var refresh: Task<Void, Never>?
    private var frame: CGRect?
    private var screen: CGSize?

    init(name: String, vm: VZVirtualMachine, bridge: Bridge) {
        self.name = name
        self.bridge = bridge
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 980, height: 660),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = String(name.dropLast(4)) + "  ·  App Cage"
        window.minSize = .init(width: 440, height: 300)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        view.virtualMachine = vm
        view.capturesSystemKeys = true
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.masksToBounds = true
        window.contentView?.addSubview(view)
        layout()
    }

    required init?(coder: NSCoder) { nil }

    func windowDidBecomeKey(_ notification: Notification) {
        refresh?.cancel()
        window?.makeFirstResponder(view)
        refresh = Task { [weak self] in
            var activate = true
            while !Task.isCancelled, let self, let bridge = self.bridge {
                if !bridge.busy {
                    do {
                        let result = try await bridge.request(activate ? .open : .bounds, self.name)
                        guard !Task.isCancelled else { return }
                        activate = false
                        self.frame = result.frame
                        self.screen = result.screen
                        self.layout()
                    } catch { bridge.message = error.localizedDescription; break }
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) { refresh?.cancel() }
    func windowDidResize(_ notification: Notification) { layout() }
    func windowWillClose(_ notification: Notification) {
        refresh?.cancel()
        view.virtualMachine = nil
        onClose?()
    }

    private func layout() {
        guard let bounds = window?.contentView?.bounds else { return }
        guard let frame, let screen, screen.width > 0, screen.height > 0,
              screen.width <= 8192, screen.height <= 8192, frame.width >= 120, frame.height >= 60,
              CGRect(origin: .zero, size: screen).contains(frame) else {
            view.frame = bounds
            return
        }
        let scale = min(2, bounds.width / frame.width, bounds.height / frame.height)
        view.frame = CGRect(x: bounds.midX - frame.midX * scale, y: bounds.midY - (screen.height - frame.midY) * scale,
                            width: screen.width * scale, height: screen.height * scale)
    }
}
