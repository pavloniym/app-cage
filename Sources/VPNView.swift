import SwiftUI

struct VPNView: View {
    @Binding var profile: Profile
    @ObservedObject var manager: Manager
    @State private var draft: VPNProfile?
    @State private var removing: VPNProfile?
    @State private var error: String?
    @State private var adapters: [String] = []

    private var collection: VPNCollection { profile.vpn ?? VPNCollection() }

    var body: some View {
        Panel("Профили VPN", "lock.shield") {
            if collection.profiles.isEmpty {
                Hint("Добавьте ссылку VLESS или Trojan. Linux-шлюз запустится вместе с контейнером и будет использовать только выбранный сервер.")
            }
            ForEach(collection.profiles) { item in
                HStack(spacing: 12) {
                    Button {
                        profile.vpn?.selected = item.id
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: collection.selected == item.id ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(collection.selected == item.id ? Color.accent : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name).fontWeight(.semibold)
                                Text(item.transport + "    " + item.endpoint).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if !item.pinned {
                                    Text("Откройте «Изменить» и сохраните IPv4 сервера.").font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Spacer()
                    Button("Изменить") { draft = item }
                    Button { removing = item } label: { Image(systemName: "trash") }.help("Удалить профиль")
                }
                Divider()
            }
            HStack {
                Button { draft = VPNProfile(id: UUID(), name: "", endpoint: "", transport: "") } label: {
                    Label("Добавить профиль", systemImage: "plus")
                }
                Spacer()
                Button("Проверить VPN") { manager.checkVPN() }
                    .disabled(collection.active?.pinned != true)
            }
            if let result = manager.vpnCheck { Hint(result) }
            Hint("Шлюз подключается к VPN-серверу через Wi-Fi или Ethernet в обход VPN на Mac. Сервер видит внешний IP этой сети.")
            DisclosureGroup("Дополнительно") {
                Picker("Сетевой интерфейс Mac", selection: $profile.adapter) {
                    Text("Автоматически").tag("")
                    ForEach(Array(Set(adapters + [profile.adapter]).subtracting([""])).sorted(), id: \.self) { name in
                        Text(name).tag(name)
                    }
                }.onAppear { adapters = Network.adapters }
                Hint("Автоматический выбор учитывает порядок сетевых служб macOS. При потере выбранного интерфейса выход блокируется.")
            }
            if let error { Hint(error) }
        }
        .onChange(of: profile.vpn) { _, _ in manager.vpnCheck = nil }
        .onChange(of: profile.adapter) { _, _ in manager.vpnCheck = nil }
        .sheet(item: $draft) { item in
            VPNEditor(original: item, adapter: profile.adapter) { saved in
                var all = collection
                if let index = all.profiles.firstIndex(where: { $0.id == saved.id }) { all.profiles[index] = saved }
                else { all.profiles.append(saved); all.selected = saved.id }
                profile.vpn = all
                error = nil
            }
        }
        .alert("Удалить профиль и запись из Связки ключей?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do {
                    try VPNSecret.remove(item.id)
                    var all = collection
                    all.profiles.removeAll { $0.id == item.id }
                    if all.selected == item.id { all.selected = nil }
                    profile.vpn = all
                    self.error = nil
                } catch { self.error = error.localizedDescription }
            }
        } message: { item in Text(item.name) }
    }
}

private struct VPNEditor: View {
    let original: VPNProfile
    let adapter: String
    let commit: (VPNProfile) -> Void
    @State private var name: String
    @State private var link = ""
    @State private var address = ""
    @State private var savedAddress: String?
    @State private var manual = false
    @State private var saving = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(original: VPNProfile, adapter: String, commit: @escaping (VPNProfile) -> Void) {
        self.adapter = adapter
        self.original = original
        self.commit = commit
        _name = State(initialValue: original.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(original.name.isEmpty ? "Новый профиль VPN" : "Изменить профиль VPN", systemImage: "key")
                .font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                GridRow {
                    Text("Ссылка")
                    SecureField(original.name.isEmpty ? "vless:// или trojan://" : "Оставьте пустым для сохранения ссылки", text: $link)
                        .onChange(of: link.isEmpty) { _, empty in
                            guard let savedAddress, !savedAddress.isEmpty else { return }
                            address = empty ? savedAddress : ""
                            manual = !address.isEmpty
                        }
                }
                GridRow {
                    Text("Название")
                    TextField("Необязательно, по умолчанию адрес сервера", text: $name)
                }
                GridRow {
                    Text("")
                    Toggle("Использовать заданный IPv4", isOn: $manual)
                }
                if manual {
                    GridRow {
                        Text("IPv4 сервера")
                        TextField("Публичный IPv4 без порта", text: $address)
                    }
                }
            }.textFieldStyle(.roundedBorder)
            Hint(manual ? "Имя TLS берётся из ссылки. Чтобы заново определить IPv4 по домену, снимите флажок и сохраните профиль." :
                 "Если в ссылке домен, при сохранении шлюз один раз запросит IPv4 у Cloudflare по HTTPS через Wi-Fi или Ethernet, вне VPN Mac. При запуске используется сохранённый IP.")
            Hint("Ссылка сохраняется в Связке ключей. Название, адрес и тип соединения видны в настройках контейнера.")
            if let error { Text(error).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                if saving { ProgressView().controlSize(.small) }
                Button(saving ? "Сохранение…" : "Сохранить") {
                    saving = true
                    Task { await save(); saving = false }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled((link.isEmpty && savedAddress == nil) || (manual && address.isEmpty))
            }
        }.frame(width: 485).padding(26).disabled(saving).interactiveDismissDisabled(saving)
        .onAppear {
            guard !original.name.isEmpty else { return }
            do {
                address = try VPNSecret.read(original.id).address.trimmingCharacters(in: .whitespacesAndNewlines)
                savedAddress = address
                manual = !address.isEmpty
            } catch { self.error = error.localizedDescription }
        }
    }

    @MainActor private func save() async {
        do {
            guard !name.contains("://") else { throw CageError("Вставьте ссылку в защищённое поле.") }
            let previous = link.isEmpty && !original.name.isEmpty ? try VPNSecret.read(original.id) : nil
            let pin = manual ? address.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard !manual || !pin.isEmpty else { throw CageError("Введите IPv4 или выключите ручную настройку.") }
            var secret = VPNSecret(link: previous?.link ?? link, address: pin)
            var connection = try VPNConnection(secret: secret)
            if connection.needsDNS {
                let ip = try await Router.resolve(connection, adapter: adapter)
                secret = VPNSecret(link: secret.link, address: ip)
                connection = try VPNConnection(secret: secret)
            }
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            try secret.store(original.id)
            commit(VPNProfile(id: original.id, name: title.isEmpty ? connection.server : title,
                              endpoint: connection.endpoint, transport: connection.transport))
            link = ""
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
