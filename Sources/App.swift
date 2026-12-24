import SwiftUI
import Virtualization

@main
struct AppCage: App {
    @NSApplicationDelegateAdaptor(Manager.self) var manager

    var body: some Scene {
        Window("App Cage", id: "manager") {
            Library(manager: manager)
                .environmentObject(manager)
                .frame(minWidth: 960, minHeight: 660)
                .tint(.accent)
        }
        .defaultSize(width: 1150, height: 790)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Новый контейнер") { manager.creating = true; manager.showMain() }
                    .keyboardShortcut("n").disabled(manager.locked)
            }
        }
        MenuBarExtra {
            Tray(manager: manager, bridge: manager.bridge)
        } label: {
            Label("App Cage", systemImage: manager.running ? "cube.fill" : "cube")
        }
    }
}

extension Color {
    static let accent = Color(red: 0.02, green: 0.55, blue: 0.53)
    static let panel = Color(nsColor: .controlBackgroundColor)
}

struct Tray: View {
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge
    @Environment(\.openWindow) var openWindow

    func show(_ role: Role?) {
        manager.viewing = role
        openWindow(id: "manager")
        manager.showMain()
    }

    var body: some View {
        Text(manager.profile?.name ?? "App Cage")
        Text(manager.status)
        if manager.running, manager.launch == .desktop, manager.profile?.mode == .protected,
           let active = manager.profile?.vpn?.active { Text("Сервер · " + active.endpoint) }
        Divider()
        Button("Открыть App Cage") { show(nil) }
        ForEach(Role.allCases) { role in
            if manager.machines[role] != nil { Button(role.title) { show(role) } }
        }
        if manager.running, bridge.connected {
            Divider()
            Button("Открыть в отдельном окне…") {
                show(nil)
                manager.choosingWindow = true
            }.disabled(bridge.busy)
            Button("Файлы гостевой системы") { manager.page = .files; show(nil) }
        }
        if manager.running {
            Divider()
            Button("Журнал сети") { manager.page = .events; show(nil) }
            Button("Выключить контейнер") { manager.stop() }
        }
        Divider()
        Button("Завершить App Cage") { NSApp.terminate(nil) }.disabled(manager.locked)
    }
}

struct Brand: View {
    var size: CGFloat = 40
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: size, height: size)
    }
}

struct Panel<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, _ icon: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label { Text(title).font(.headline) } icon: { Image(systemName: icon).foregroundStyle(Color.accent) }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.primary.opacity(0.08)))
    }
}

struct Hint: View {
    let value: String
    init(_ value: String) { self.value = value }
    var body: some View {
        Text(value).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).lineSpacing(2)
    }
}

struct Library: View {
    @ObservedObject var manager: Manager
    @State private var removing = false
    var body: some View {
        VStack(spacing: 0) {
            if let role = manager.viewing, let vm = manager.machines[role] {
                Console(vm: vm, role: role, manager: manager, bridge: manager.bridge)
            } else {
                NavigationSplitView {
                    sidebar.navigationSplitViewColumnWidth(min: 205, ideal: 235, max: 285)
                } detail: {
                    if let profile = manager.profile {
                        Detail(profile: binding(profile), manager: manager, bridge: manager.bridge)
                            .id(profile.id)
                    } else {
                        VStack(spacing: 18) {
                            Brand(size: 116)
                            Text("Изолированная macOS на вашем Mac").font(.title.bold())
                            Text("У каждого контейнера свои диски, учётная запись и правила доступа.\nУстанавливайте программы прямо в гостевой macOS.")
                                .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(4)
                            Button("Создать контейнер") { manager.creating = true }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                        }
                    }
                }
            }
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Divider()
                Text("App Cage \(version)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 4)
            }
        }
        .sheet(isPresented: $manager.choosingWindow) { GuestLauncher(manager: manager, bridge: manager.bridge) }
        .sheet(isPresented: $manager.creating) { CreateProfile(manager: manager) }
        .alert("App Cage", isPresented: Binding(get: { manager.error != nil }, set: { if !$0 { manager.error = nil } })) {
            Button("Закрыть") { manager.error = nil }
        } message: { Text(manager.error ?? "") }
        .alert("Переместить контейнер в Корзину?", isPresented: $removing) {
            Button("Отмена", role: .cancel) {}
            Button("В Корзину", role: .destructive) { if let profile = manager.profile { manager.remove(profile) } }
        } message: { Text("Данные контейнера будут перемещены в Корзину, его профили VPN удалены из Связки ключей. Общая база и папки Mac сохранятся.") }
    }

    private func binding(_ profile: Profile) -> Binding<Profile> {
        Binding(get: { manager.profiles.first(where: { $0.id == profile.id }) ?? profile }, set: { value in
            if let idx = manager.profiles.firstIndex(where: { $0.id == profile.id }) {
                manager.profiles[idx] = value
            }
        })
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Brand(size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text("App Cage").font(.title2.bold())
                    Text("Локальная библиотека").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(.horizontal, 12).padding(.vertical, 16)
            List(selection: Binding(get: { manager.selected }, set: { id in
                guard !manager.locked, let id else { return }
                manager.selected = id
                manager.page = .overview
                manager.events = []
            })) {
                Section("Контейнеры") {
                    ForEach(manager.profiles) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.mode.icon).font(.title3).frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).lineLimit(1).font(.body.weight(.medium))
                                Text(item.mode.title).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(minWidth: 106, maxWidth: .infinity, alignment: .leading)
                            if item.id == manager.selected && manager.running {
                                Circle().fill(manager.blocked ? Color.orange : .mint).frame(width: 7, height: 7)
                            }
                        }.tag(item.id).padding(.vertical, 5)
                    }
                }
            }.listStyle(.sidebar)
            if let profile = manager.profile {
                VStack(alignment: .leading, spacing: 8) {
                    Label(manager.status, systemImage: manager.running ? "circle.fill" : "circle")
                        .font(.caption.weight(.medium)).lineLimit(2)
                    if let bytes = try? profile.location.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
                        Text("Свободно \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            Divider()
            HStack {
                Button { manager.creating = true } label: { Label("Создать", systemImage: "plus") }
                Spacer()
                Button { removing = true } label: { Image(systemName: "trash") }.disabled(manager.profile == nil)
            }.buttonStyle(.plain).padding(16).disabled(manager.locked)
        }
    }
}

struct CreateProfile: View {
    @ObservedObject var manager: Manager
    @State private var profile = Profile()
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Brand(size: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Новый контейнер").font(.title2.bold())
                    Hint("Диски появятся после установки macOS.")
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 14) {
                GridRow {
                    Text("Название")
                    TextField("Рабочий Mac", text: $profile.name).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Сеть")
                    Picker("", selection: $profile.mode) {
                        ForEach(NetworkMode.allCases) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                }
                GridRow {
                    Text("Диск")
                    Picker("", selection: $profile.disk) {
                        ForEach([48, 64, 96, 128, 256, 512], id: \.self) { Text("\($0) ГиБ").tag($0) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Хранилище")
                    HStack {
                        Text(profile.location.path).truncationMode(.middle).lineLimit(1).foregroundStyle(.secondary)
                        Spacer()
                        Button("Выбрать…") {
                            if let folder = chooseFolder() { profile.location = folder }
                        }
                    }
                }
            }
            Hint("Выберите том APFS. Для повторного использования базы выберите ту же папку и ёмкость диска. Linux-шлюз работает в памяти.")
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Создать") {
                    profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    manager.add(profile)
                    dismiss()
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(26).frame(width: 550)
    }
}

func chooseFolder() -> URL? {
    let dialog = NSOpenPanel()
    dialog.canChooseDirectories = true
    dialog.canChooseFiles = false
    dialog.canCreateDirectories = true
    return dialog.runModal() == .OK ? dialog.url?.resolvingSymlinksInPath() : nil
}

struct MachineDisplay: NSViewRepresentable {
    let machine: VZVirtualMachine
    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = VZVirtualMachineView()
        view.capturesSystemKeys = true
        view.virtualMachine = machine
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }
    func updateNSView(_ nsView: VZVirtualMachineView, context: Context) { nsView.virtualMachine = machine }
}

struct Console: View {
    let vm: VZVirtualMachine
    let role: Role
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge
    @State private var force = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Button { manager.viewing = nil } label: { Label("Контейнер", systemImage: "chevron.left") }
                Label(role.title, systemImage: role.icon).foregroundStyle(.secondary)
                Spacer()
                if bridge.connected {
                    Button { manager.choosingWindow = true } label: { Label("Отдельное окно", systemImage: "macwindow") }
                        .disabled(bridge.busy)
                }
                Text(manager.status).font(.callout).foregroundStyle(.secondary)
                Menu {
                    Button("Запросить выключение") { manager.stop() }
                    Button("Отключить питание…", role: .destructive) { force = true }
                } label: { Image(systemName: "power") }.fixedSize()
            }.padding(12)
            if manager.launch != .desktop {
                Text("После настройки учётной записи откройте Finder → Install → Install.command. Затем выключите гостевую macOS.")
                    .font(.callout).padding(.bottom, 10)
            }
            MachineDisplay(machine: vm).id(role).background(.black)
        }
        .alert("Принудительно выключить контейнер?", isPresented: $force) {
            Button("Отмена", role: .cancel) {}
            Button("Отключить", role: .destructive) { manager.stop(force: true) }
        } message: { Text("Несохранённые данные могут быть потеряны.") }
    }
}
