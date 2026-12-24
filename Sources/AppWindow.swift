import SwiftUI
import Virtualization

enum CoherenceSheet: Int, Identifiable {
    case launch, choose
    var id: Int { rawValue }
}

struct GuestLauncher: View {
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge
    let mode: CoherenceSheet
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var catalog: [GuestApp]?
    @State private var selection = Set<String>()
    @State private var search = ""
    @State private var error: String?
    @State private var revision = 0

    private var choosing: Bool { mode == .choose || editing }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(choosing ? "Программы Coherence" : "Coherence", systemImage: "macwindow.on.rectangle")
                    .font(.title2.bold())
                Spacer()
                Text(manager.profile?.name ?? "").foregroundStyle(.secondary).lineLimit(1)
            }
            if !manager.canOpenWindows {
                ContentUnavailableView("Нет связи с гостевой macOS", systemImage: "desktopcomputer",
                                       description: Text("Запустите машину и войдите в учётную запись с гостевым компонентом."))
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            } else if let profile = manager.profile {
                if choosing {
                    picker(profile)
                        .task(id: revision) {
                            do {
                                let result = try await bridge.applications(refresh: revision > 0)
                                guard !Task.isCancelled else { return }
                                catalog = result
                                error = nil
                            } catch {
                                if !Task.isCancelled { self.error = error.localizedDescription }
                            }
                        }
                } else {
                    Hint("В отдельных окнах откроются только выбранные программы этого контейнера.")
                    List(profile.selectedApps) { app in
                        Button { manager.launchCoherence(app) } label: {
                            HStack {
                                row(app)
                                Spacer()
                                Image(systemName: "macwindow.badge.plus")
                            }.contentShape(Rectangle()).padding(.vertical, 4)
                        }.buttonStyle(.plain)
                    }.disabled(bridge.busy)
                    HStack {
                        Button("Изменить выбор…") { editing = true }
                        Spacer()
                        Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .frame(width: 490, height: 460).padding(24)
        .onAppear { selection = Set(manager.profile?.selectedApps.map(\.path) ?? []) }
    }

    @ViewBuilder private func picker(_ profile: Profile) -> some View {
        let installed = Set((catalog ?? []).map(\.path))
        let missing = profile.selectedApps.filter { !installed.contains($0.path) }
        let apps = (catalog ?? []) + missing
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = query.isEmpty ? apps : apps.filter { $0.name.localizedCaseInsensitiveContains(query) }
        Hint("Отметьте программы из гостевой macOS. В меню Coherence будут только они. Выбор сохраняется для этого контейнера.")
        HStack {
            TextField("Поиск по названию", text: $search).textFieldStyle(.roundedBorder)
            Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }
                .help("Обновить список из гостевой macOS").disabled(bridge.busy)
        }
        if let error { Hint(error) }
        if catalog == nil {
            if error == nil { ProgressView("Получение программ…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { Spacer() }
        } else if rows.isEmpty {
            ContentUnavailableView(query.isEmpty ? "Программы не найдены" : "Нет совпадений", systemImage: "magnifyingglass")
        } else {
            List(rows) { app in
                Toggle(isOn: Binding(get: { selection.contains(app.path) }, set: { enabled in
                    if enabled { selection.insert(app.path) } else { selection.remove(app.path) }
                })) {
                    HStack {
                        row(app)
                        if !installed.contains(app.path) { Text("Не найдена").font(.caption).foregroundStyle(.orange) }
                    }
                }.toggleStyle(.checkbox).padding(.vertical, 3)
            }
        }
        HStack {
            Text("Выбрано \(selection.count)").foregroundStyle(.secondary)
            Button("Снять все") { selection.removeAll() }.disabled(selection.isEmpty)
            Spacer()
            Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Сохранить") {
                manager.selectCoherenceApps(apps.filter { selection.contains($0.path) }, for: profile.id)
                manager.page = .sharing
                dismiss()
            }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(catalog == nil || bridge.busy)
        }
    }

    private func row(_ app: GuestApp) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(app.name).fontWeight(.medium).lineLimit(1)
            Text(app.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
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
                        if activate || self.frame != result.frame || self.screen != result.screen {
                            self.frame = result.frame
                            self.screen = result.screen
                            self.hint.stringValue = "Окно не на переднем плане. Проверьте экран контейнера."
                            self.layout()
                        }
                        activate = false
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
