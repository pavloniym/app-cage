import SwiftUI
import UniformTypeIdentifiers

struct StorageView: View {
    let profile: Profile
    @ObservedObject var manager: Manager
    @State private var showingIDs = false
    private var installed: Bool { profile.installed(.desktop) }

    var body: some View {
        Panel("Рабочая система", "desktopcomputer") {
            if installed {
                HStack {
                    Label("macOS установлена", systemImage: "checkmark.circle.fill").foregroundStyle(Color.accent)
                    Spacer()
                    Text("Диск до \(profile.disk) ГиБ").foregroundStyle(.secondary)
                }
                Hint("Устанавливайте программы в гостевой macOS. Доступ к файлам Mac настраивается в разделе «Папки и окна».")
            } else {
                if !manager.bases.isEmpty {
                    Text("Готовая база на этом томе").fontWeight(.medium)
                    ForEach(manager.bases) { base in
                        HStack {
                            Label("macOS \(base.build) · \(base.capacity) ГиБ", systemImage: "square.on.square")
                            Spacer()
                            Button("Создать клон") { manager.install(base: base) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    Hint("Клон использует общие блоки чистой установки. При первом входе создайте отдельную учётную запись в macOS.")
                    Divider()
                }
                Hint("Для новой базы выберите IPSW или загрузите совместимую macOS. После установки App Cage удалит собственную загрузку и сохранит исходный файл, выбранный вручную.")
                HStack {
                    Button("Выбрать IPSW…") {
                        let dialog = NSOpenPanel()
                        dialog.allowedContentTypes = [UTType(filenameExtension: "ipsw") ?? .data]
                        if dialog.runModal() == .OK, let url = dialog.url { manager.chooseImage(url) }
                    }
                    Button("Загрузить с Apple") { manager.downloadImage() }
                    Spacer()
                    Button("Установить macOS") { manager.install() }.disabled(manager.ipsw == nil)
                }
                if let url = manager.ipsw {
                    Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }.disabled(manager.settingsLocked)

        Panel("Место на диске", "internaldrive") {
            if let usage = manager.usage {
                HStack(spacing: 26) {
                    metric("Собственные данные", usage.exclusive)
                    Divider().frame(height: 44)
                    metric("С учётом общих блоков", usage.allocated)
                    Spacer()
                    Button { manager.refreshStorage() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Обновить объём")
                }
                if let exclusive = usage.exclusive, usage.allocated > 0 {
                    GeometryReader { rect in
                        Capsule().fill(.secondary.opacity(0.18))
                            .overlay(alignment: .leading) {
                                Capsule().fill(Color.accent)
                                    .frame(width: rect.size.width * min(1, max(0, CGFloat(exclusive) / CGFloat(usage.allocated))))
                            }
                    }.frame(height: 7)
                }
                if let base = manager.baseUsage {
                    LabeledContent("Базовый образ на томе", value: DiskUsage.size(base.allocated))
                }
                if let legacy = manager.legacyUsage {
                    Hint("В контейнере сохранился прежний диск шлюза macOS (\(DiskUsage.size(legacy.allocated))). Он не запускается и не удаляется автоматически.")
                }
                Hint("Собственные данные занимают блоки, которые не используются клонами и снимками APFS. Объёмы контейнера и базы пересекаются. Складывать их нельзя.")
            } else {
                Hint("Не удалось прочитать размеры файлов. Проверьте подключение тома.")
            }
            if profile.mode == .protected {
                LabeledContent("Linux-шлюз", value: "Без диска · 512 МиБ RAM")
            }
            DisclosureGroup("Путь и идентификаторы", isExpanded: $showingIDs) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(profile.root.path).textSelection(.enabled).font(.caption.monospaced())
                    if let info = try? MachineInfo.read(profile.directory(.desktop)) {
                        Text("MAC \(info.mac)  ·  ID \(info.identity.base64EncodedString().prefix(24))…")
                            .font(.caption.monospaced()).textSelection(.enabled)
                        if let id = info.baseID { Hint("База \(id)") }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
        }
        .task(id: manager.page) { manager.refreshStorage() }
    }

    private func metric(_ name: String, _ bytes: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).foregroundStyle(.secondary).font(.caption)
            Text(bytes.map(DiskUsage.size) ?? "Нет данных").font(.title2.weight(.semibold)).monospacedDigit()
        }
    }
}
