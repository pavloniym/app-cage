import SwiftUI

// Producers write into a bounded buffer. Only the journal tab observes event updates.
final class NetworkJournal: ObservableObject, @unchecked Sendable {
    private let lock = NSLock()
    private let capacity = 1000
    private var pending: [Event] = []
    private var scheduled = false
    @Published private(set) var events: [Event] = []

    func append(_ batch: [Event]) {
        guard !batch.isEmpty else { return }
        lock.lock()
        pending.append(contentsOf: batch.suffix(capacity))
        if pending.count >= capacity * 2 { pending = Array(pending.suffix(capacity)) }
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in self?.flush() }
        }
    }

    @MainActor private func flush() {
        lock.lock()
        let batch = pending.suffix(capacity)
        pending = []
        scheduled = false
        lock.unlock()
        guard !batch.isEmpty else { return }
        events = Array(events.suffix(capacity - batch.count) + batch)
    }

    @MainActor func clear() {
        lock.lock()
        pending.removeAll()
        lock.unlock()
        events = []
    }
}

struct JournalView: View {
    @ObservedObject var journal: NetworkJournal
    @State private var filter = ""

    var body: some View {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = query.isEmpty ? Array(journal.events.reversed()) :
            journal.events.reversed().filter { $0.target.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 10) {
            HStack {
                TextField("Поиск по домену или адресу", text: $filter).textFieldStyle(.roundedBorder)
                Button("Очистить") { journal.clear(); filter = "" }.disabled(journal.events.isEmpty)
            }
            Group {
                if !rows.isEmpty {
                    eventTable(rows)
                } else if query.isEmpty {
                    ContentUnavailableView("Журнал пуст", systemImage: "list.bullet.rectangle",
                                           description: Text("Здесь появятся сетевые события контейнера."))
                } else {
                    ContentUnavailableView {
                        Label("Совпадений нет", systemImage: "magnifyingglass")
                    } actions: {
                        Button("Сбросить поиск") { filter = "" }
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Hint("Последние 1 000 событий в памяти. Видны TCP-адреса и обычные DNS-запросы. HTTPS и защищённый DNS не расшифровываются. При высокой нагрузке часть событий пропускается.")
        }.padding(20)
    }

    private func eventTable(_ rows: [Event]) -> some View {
        Table(rows) {
            TableColumn("Время") { item in Text(item.date.formatted(date: .omitted, time: .standard)).monospacedDigit() }.width(80)
            TableColumn("Слой", value: \.source).width(78)
            TableColumn("Тип", value: \.kind).width(48)
            TableColumn("Назначение") { item in
                Text(item.target).lineLimit(1).truncationMode(.middle).help(item.target)
            }
            TableColumn("Результат") { item in
                switch item.result {
                case "selected": Text("Выбран").foregroundStyle(.secondary)
                case "connected": Text("Открыто").foregroundStyle(Color.accent)
                case "online": Text("Проверен").foregroundStyle(Color.accent)
                case "offline": Text("Блокировка").foregroundStyle(.orange)
                case "blocked": Text("Запрещено").foregroundStyle(.orange)
                default: Text("Не удалось").foregroundStyle(.orange)
                }
            }.width(114)
        }
    }
}
