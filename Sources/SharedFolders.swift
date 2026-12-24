import SwiftUI

struct SharedFolders: View {
    @Binding var profile: Profile
    @ObservedObject var manager: Manager
    @State private var editing: UUID?
    @State private var alias = ""

    var body: some View {
        Panel("Папки Mac", "folder") {
            Hint("В гостевой macOS нажмите ⇧⌘G в Finder и укажите путь к папке. Сеть и гостевой компонент не требуются.")
            Text(Folder.mount).font(.body.monospaced()).textSelection(.enabled)
            ForEach(profile.folders) { folder in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(folder.url.path).lineLimit(1).truncationMode(.middle).help(folder.url.path)
                        Label(folder.guestPath, systemImage: "arrow.turn.down.right")
                            .font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Только чтение", isOn: Binding(get: { folder.readOnly }, set: { value in
                        update(folder.id) { $0.readOnly = value }
                    }))
                    Button { alias = folder.name; editing = folder.id } label: { Image(systemName: "pencil") }
                        .help("Изменить имя внутри macOS")
                    Button { profile.folders.removeAll { $0.id == folder.id } } label: { Image(systemName: "minus.circle") }
                        .help("Отключить папку")
                }
                if editing == folder.id {
                    HStack {
                        Text(Folder.mount + "/").font(.callout.monospaced())
                        TextField("Имя в гостевой macOS", text: $alias).textFieldStyle(.roundedBorder)
                            .onSubmit { rename(folder.id) }
                        Button("Отмена") { editing = nil }
                        Button("Сохранить") { rename(folder.id) }.disabled(alias.isEmpty)
                    }
                }
            }
            Button("Добавить папку…") {
                guard let url = chooseFolder() else { return }
                do {
                    var copy = profile
                    var folder = try Folder(url)
                    var suffix = 2
                    while copy.folders.contains(where: { $0.name.caseInsensitiveCompare(folder.name) == .orderedSame }) {
                        folder.alias = url.lastPathComponent + " " + String(suffix)
                        suffix += 1
                    }
                    copy.folders.append(folder)
                    try manager.validate(copy)
                    profile = copy
                } catch { manager.error = error.localizedDescription }
            }
            Hint("Доступ действует для всей гостевой системы. С отключённым режимом «Только чтение» изменения и удаления сразу применяются на Mac. Менять настройки можно после выключения.")
        }
        .disabled(manager.settingsLocked)
    }

    private func rename(_ id: UUID) {
        update(id) { $0.alias = alias.trimmingCharacters(in: .whitespacesAndNewlines) }
        if manager.error == nil { editing = nil }
    }

    private func update(_ id: UUID, change: (inout Folder) -> Void) {
        guard !manager.settingsLocked, let index = profile.folders.firstIndex(where: { $0.id == id }) else { return }
        var copy = profile
        change(&copy.folders[index])
        do {
            try manager.validate(copy)
            profile = copy
        } catch { manager.error = error.localizedDescription }
    }
}
