import SwiftUI
import Virtualization

struct GuestLauncher: View {
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [GuestApp]?
    @State private var search = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(manager.profile?.name ?? "App Cage", systemImage: "cube.fill").font(.title2.bold())
            TextField("Найти программу внутри контейнера", text: $search).textFieldStyle(.roundedBorder)
            if let error {
                Hint(error)
                Spacer()
            } else if let apps {
                List(apps.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { item in
                    Button {
                        guard let vm = manager.machines[.desktop], let profile = manager.profile else { return }
                        dismiss()
                        manager.viewing = nil
                        bridge.show(item, on: vm, container: profile.name)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.name).fontWeight(.medium)
                                Text(item.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Image(systemName: "macwindow.badge.plus")
                        }.contentShape(Rectangle()).padding(.vertical, 4)
                    }.buttonStyle(.plain)
                }.disabled(!bridge.connected)
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            HStack {
                Hint("Откроется область экрана гостевой macOS. Для работы с меню и диалогами вернитесь к полному экрану.")
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.frame(width: 460, height: 480).padding(24)
        .task {
            do {
                let response = try await bridge.request(.catalog, "")
                guard let list = response.apps else { throw Wire.Failure.invalid }
                apps = list
                if list.isEmpty { error = "Не найдены программы в каталогах Applications гостевой macOS." }
            } catch {
                self.error = "Не удалось получить список программ. Обновите гостевой компонент с диска Install и войдите в macOS."
            }
        }
    }
}

// This is a viewport onto the shared display. Virtualization handles all input.
// Inactive windows hide the display instead of following unrelated guest apps.
@MainActor
final class AppWindow: NSWindowController, NSWindowDelegate {
    private let view = VZVirtualMachineView()
    private let clip = NSView()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private weak var bridge: Bridge?
    private let app: GuestApp
    private var refresh: Task<Void, Never>?
    private var frame: CGRect?
    private var screen: CGSize?
    var onClose: (() -> Void)?

    init(app: GuestApp, container: String, vm: VZVirtualMachine, bridge: Bridge) {
        self.app = app
        self.bridge = bridge
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 980, height: 660),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = String(app.name.prefix(100)) + "  ·  " + container
        let badge = NSTitlebarAccessoryViewController()
        badge.layoutAttribute = .right
        let icon = NSImageView(frame: NSRect(x: 0, y: 0, width: 38, height: 22))
        icon.image = NSImage(systemSymbolName: "cube.fill", accessibilityDescription: "App Cage")
        icon.contentTintColor = .systemTeal
        icon.toolTip = "App Cage · " + container
        badge.view = icon
        window.addTitlebarAccessoryViewController(badge)
        window.minSize = .init(width: 440, height: 300)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        hint.alignment = .center
        hint.textColor = .secondaryLabelColor
        window.contentView?.addSubview(hint)
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        clip.isHidden = true
        window.contentView?.addSubview(clip)
        view.virtualMachine = vm
        view.capturesSystemKeys = true
        clip.addSubview(view)
        layout()
    }

    required init?(coder: NSCoder) { nil }

    func windowDidBecomeKey(_ notification: Notification) {
        refresh?.cancel()
        hint.stringValue = "Поиск окна в гостевой macOS…"
        refresh = Task { [weak self] in
            var activate = true
            while !Task.isCancelled, let self, let bridge = self.bridge {
                if !bridge.busy {
                    do {
                        let result = try await bridge.request(activate ? .open : .bounds, self.app.path)
                        guard !Task.isCancelled else { return }
                        activate = false
                        self.frame = result.frame
                        self.screen = result.screen
                        self.hint.stringValue = "Окно не на переднем плане. Проверьте экран контейнера."
                        self.layout()
                    } catch {
                        guard !Task.isCancelled else { return }
                        self.clip.isHidden = true
                        self.hint.stringValue = error.localizedDescription
                        break
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        refresh?.cancel()
        frame = nil
        hint.stringValue = "Выберите окно для продолжения работы в контейнере."
        layout()
    }

    func windowDidResize(_ notification: Notification) { layout() }
    func windowWillClose(_ notification: Notification) {
        refresh?.cancel()
        view.virtualMachine = nil
        onClose?()
    }

    private func layout() {
        guard let bounds = window?.contentView?.bounds else { return }
        hint.frame = CGRect(x: 24, y: bounds.midY - 30, width: max(0, bounds.width - 48), height: 60)
        guard let frame, let screen, screen.width > 0, screen.height > 0,
              screen.width <= 8192, screen.height <= 8192, frame.width >= 120, frame.height >= 60,
              CGRect(origin: .zero, size: screen).contains(frame) else {
            clip.isHidden = true
            return
        }
        let scale = min(2, bounds.width / frame.width, bounds.height / frame.height)
        let size = CGSize(width: frame.width * scale, height: frame.height * scale)
        clip.frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        view.frame = CGRect(x: -frame.minX * scale, y: -(screen.height - frame.maxY) * scale,
                            width: screen.width * scale, height: screen.height * scale)
        if clip.isHidden {
            clip.isHidden = false
            window?.makeFirstResponder(view)
        }
    }
}
