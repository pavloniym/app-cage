import SwiftUI

struct GuestFiles: View {
    @ObservedObject var bridge: Bridge
    let active: Bool
    let integrated: Bool
    @State private var filter = ""
    @State private var monitoring = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if bridge.connected {
                HStack {
                    Picker("", selection: $monitoring) {
                        Text("Обзор диска").tag(false)
                        Text("Открытые на запись").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 320).disabled(bridge.busy)
                    Spacer()
                    TextField("Фильтр", text: $filter).frame(width: 170).textFieldStyle(.roundedBorder)
                    Button { monitoring ? bridge.snapshot() : bridge.browse(bridge.path) } label: {
                        Image(systemName: "arrow.clockwise")
                    }.disabled(bridge.busy)
                }
                .onChange(of: monitoring) { _, value in
                    filter = ""
                    if value { bridge.snapshot() }
                }
                if monitoring {
                    writers
                } else {
                    browser
                }
                if bridge.busy { ProgressView().controlSize(.small) }
            } else {
                ContentUnavailableView("Файлы гостевой системы", systemImage: "folder.badge.gearshape",
                    description: Text(!integrated ? "Включите гостевой компонент в разделе «Папки и окна» и примените настройки через Install.command." :
                                        active ? "Войдите в рабочую macOS. Если компонент ещё не установлен, запустите Install.command с установочного диска." : "Запустите контейнер и войдите в рабочую macOS."))
            }
            if let message = bridge.message { Hint(message) }
        }
        .padding(20)
        .task(id: bridge.connected) { if bridge.connected && bridge.path.isEmpty { bridge.browse("") } }
    }

    @ViewBuilder private var writers: some View {
        Table(bridge.writers.filter { filter.isEmpty || $0.command.localizedCaseInsensitiveContains(filter) ||
            $0.path.localizedCaseInsensitiveContains(filter) }) {
            TableColumn("Процесс", value: \.command).width(130)
            TableColumn("PID", value: \.pid).width(58)
            TableColumn("Файл") { writer in
                Button {
                    monitoring = false
                    bridge.browse((writer.path as NSString).deletingLastPathComponent)
                } label: { Text(writer.path).lineLimit(1).truncationMode(.middle) }
                    .buttonStyle(.plain).help(writer.path)
            }
        }.disabled(bridge.busy)
        Hint("Снимок файлов, открытых для записи процессами гостевого пользователя. Нажмите на путь для перехода к папке. Обновляйте вручную.")
    }

    @ViewBuilder private var browser: some View {
        HStack {
            Button { bridge.browse("") } label: { Image(systemName: "house") }.help("Домашняя папка")
            Button { bridge.browse("/") } label: { Image(systemName: "internaldrive") }.help("Корень диска")
            Button { bridge.browse((bridge.path as NSString).deletingLastPathComponent) } label: { Image(systemName: "arrow.up") }
                .disabled(bridge.path.isEmpty || bridge.path == "/")
            Text(bridge.path).font(.body.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Spacer()
        }.disabled(bridge.busy)
        Table(bridge.entries.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }) {
            TableColumn("Имя") { file in
                Button {
                    if file.folder { filter = ""; bridge.browse(file.path) }
                    else { bridge.export(file) }
                } label: {
                    Label(file.name, systemImage: file.folder ? "folder.fill" : "doc")
                        .lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.plain)
            }
            TableColumn("Изменено") { file in
                if let date = file.modified { Text(date.formatted(date: .numeric, time: .shortened)) }
            }.width(145)
            TableColumn("Размер") { file in
                Text(file.folder ? "—" : ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
            }.width(85)
            TableColumn("Экспорт") { file in
                Button(file.folder ? "В ZIP…" : "Скачать…") { bridge.export(file) }
            }.width(95)
        }.disabled(bridge.busy)
        Hint("Чтение с правами гостевой учётной записи. Для согласованного архива сначала закройте приложение, которое пишет в папку.")
    }
}
