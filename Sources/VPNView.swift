import SwiftUI

struct VPNView: View {
    @Binding var profile: Profile
    @State private var draft: VPNProfile?
    @State private var removing: VPNProfile?
    @State private var error: String?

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
                if collection.active == nil {
                    Label("Запуск заблокирован", systemImage: "lock").foregroundStyle(.secondary)
                }
            }
            if let error { Hint(error) }
        }
        .sheet(item: $draft) { item in
            VPNEditor(original: item) { saved in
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

        Panel("Linux-шлюз · Xray", "checkmark.shield") {
            LabeledContent("Разрешённый выход", value: collection.active?.endpoint ?? "Нет")
            Picker("Внешний интерфейс", selection: $profile.adapter) {
                Text("Системный маршрут").tag("")
                ForEach(Array(Set(Network.adapters + [profile.adapter]).subtracting([""])).sorted(), id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            Hint("Шлюз работает в памяти без отдельного диска. Доступ разрешён только к IP и порту активного профиля. При отказе шлюза переход на прямую сеть отключён.")
            Hint("Если выбран конкретный адаптер, новые соединения при его недоступности блокируются. Внешний IP VPN этим параметром не проверяется.")
        }
    }
}

private struct VPNEditor: View {
    let original: VPNProfile
    let commit: (VPNProfile) -> Void
    @State private var name: String
    @State private var link = ""
    @State private var address = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(original: VPNProfile, commit: @escaping (VPNProfile) -> Void) {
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
                    Text("Название")
                    TextField("Мой сервер", text: $name)
                }
                GridRow {
                    Text("Ссылка")
                    SecureField(original.name.isEmpty ? "vless:// или trojan://" : "Оставьте пустым для сохранения ссылки", text: $link)
                }
                GridRow {
                    Text("IPv4 сервера")
                    TextField(original.endpoint.isEmpty ? "Если в ссылке указан домен" : original.endpoint, text: $address)
                }
            }.textFieldStyle(.roundedBorder)
            Hint("Используйте ссылку одного сервера с TLS или REALITY. Для домена укажите IPv4, чтобы не запрашивать DNS на Mac. Имя для TLS берётся из ссылки.")
            Hint("Ссылка сохраняется в Связке ключей. Название, адрес и тип соединения видны в настройках контейнера.")
            if let error { Text(error).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") { save() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.frame(width: 485).padding(26)
    }

    private func save() {
        do {
            guard !name.contains("://") else { throw CageError("Вставьте ссылку в защищённое поле и задайте отдельное название.") }
            let previous = link.isEmpty && !original.name.isEmpty ? try VPNSecret.read(original.id) : nil
            let secret = VPNSecret(link: previous?.link ?? link, address: address.isEmpty ? previous?.address ?? "" : address)
            let connection = try VPNConnection(secret: secret)
            try secret.store(original.id)
            commit(VPNProfile(id: original.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                              endpoint: connection.endpoint, transport: connection.transport))
            link = ""
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
