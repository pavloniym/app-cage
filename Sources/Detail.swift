import SwiftUI

struct Detail: View {
    @Binding var profile: Profile
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            PowerHint(manager: manager).padding(.horizontal, 26).padding(.bottom, 10)
            Picker("", selection: $manager.page) {
                ForEach(Page.allCases) { page in Text(page.rawValue).tag(page) }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.large).padding(.horizontal, 26).padding(.bottom, 16)
            if let activity = manager.activity {
                HStack {
                    if let progress = manager.progress {
                        ProgressView(progress).frame(maxWidth: 250)
                        Button("Отмена") { manager.cancel() }.disabled(!progress.isCancellable)
                    } else { ProgressView().controlSize(.small) }
                    Text(activity).lineLimit(1)
                    Spacer()
                }.padding(.horizontal, 26).padding(.bottom, 16)
            }
            Divider()
            switch manager.page {
            case .events, .files:
                // Native tables must measure inside the space left by the header and tabs.
                GeometryReader { area in
                    Group {
                        if manager.page == .events { journal }
                        else { GuestFiles(bridge: bridge, manager: manager) }
                    }
                    .frame(width: area.size.width, height: area.size.height)
                }
            default:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch manager.page {
                        case .overview: overview
                        case .sharing: sharing
                        case .network: network
                        default: EmptyView()
                        }
                    }.padding(26)
                }.id(manager.page)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 23, weight: .medium)).foregroundStyle(.white)
                .frame(width: 50, height: 50)
                .background(LinearGradient(colors: [.accent, Color(red: 0.06, green: 0.28, blue: 0.36)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 5) {
                Text(profile.name).font(.title.bold()).lineLimit(1)
                HStack(spacing: 6) {
                    PowerBadge(state: manager.power)
                    if manager.running {
                        Text(manager.networkStatus).foregroundStyle(manager.blocked ? Color.orange : .secondary)
                    } else if !manager.sleeping {
                        Text("·  \(profile.cores) CPU  ·  \(profile.ram) ГиБ RAM").foregroundStyle(.secondary)
                    }
                }.font(.callout).lineLimit(1)
            }
            Spacer(minLength: 0)
            if manager.running {
                Button { manager.viewing = .desktop } label: { Label("Экран", systemImage: "desktopcomputer") }
                MachineControls(manager: manager, bridge: bridge)
            } else {
                if manager.page != .sharing {
                    Button { manager.openCoherence() } label: { Label("Coherence", systemImage: "macwindow.on.rectangle") }
                }
                Button { manager.start(.desktop) } label: {
                    Label(manager.sleeping ? "Разбудить" : "Запустить", systemImage: manager.sleeping ? "sun.max.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(manager.locked || !profile.installed(.desktop) ||
                          (profile.mode == .protected && profile.vpn?.active?.pinned != true))
            }
        }.padding(.horizontal, 26).padding(.vertical, 22)
    }

    @ViewBuilder private var overview: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: profile.mode.icon).font(.system(size: 30)).foregroundStyle(.mint)
            VStack(alignment: .leading, spacing: 6) {
                Text(profile.mode.title).font(.headline)
                Text(route).font(.callout).foregroundStyle(.white.opacity(0.78)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Настройки сети") { manager.page = .network }.buttonStyle(.bordered)
        }
        .foregroundStyle(.white).padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Color(red: 0.08, green: 0.19, blue: 0.24), Color(red: 0.09, green: 0.31, blue: 0.33)],
                                   startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 16))
        StorageView(profile: profile, manager: manager)
        Panel("Рабочая macOS", "slider.horizontal.3") {
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 12) {
                GridRow {
                    Text("Название")
                    TextField("Контейнер", text: $profile.name).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Язык и регион")
                    Picker("", selection: $profile.language) {
                        ForEach(Profile.locales, id: \.self) { locale in
                            Text(Locale(identifier: "ru_RU").localizedString(forIdentifier: locale) ?? locale).tag(locale)
                        }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Часовой пояс")
                    Picker("", selection: $profile.timeZone) {
                        ForEach(Array(Set(TimeZone.knownTimeZoneIdentifiers + ["UTC"])).sorted(), id: \.self) { Text($0).tag($0) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Ресурсы")
                    HStack(spacing: 26) {
                        Stepper("\(profile.cores) CPU", value: $profile.cores, in: 2...max(2, ProcessInfo.processInfo.processorCount))
                        Stepper("\(profile.ram) ГиБ RAM", value: $profile.ram,
                                in: 4...max(4, Int(ProcessInfo.processInfo.physicalMemory >> 30) - 4))
                    }.fixedSize()
                }
            }
            Hint("Язык и часовой пояс можно применить через Install.command в разделе «Папки и окна» или задать внутри macOS.")
        }.disabled(manager.settingsLocked)
    }

    private var route: String {
        switch profile.mode {
        case .offline: return "Сетевой адаптер отключён. Общие папки доступны только по вашему выбору."
        case .protected:
            guard let active = profile.vpn?.active, active.pinned else { return "Для запуска выберите профиль VPN с сохранённым IPv4." }
            return active.name + " · " + active.endpoint + " · При обрыве VPN сеть блокируется."
        }
    }

    @ViewBuilder private var sharing: some View {
        CoherencePanel(profile: $profile, manager: manager, bridge: bridge)
        SharedFolders(profile: $profile, manager: manager)
        Panel("Язык, часовой пояс и удаление компонента", "opticaldisc") {
            Hint("Для применения языка и часового пояса откройте Install.command с диска Install и введите пароль администратора гостевой macOS. При выключенной интеграции команда также удалит компонент, при включённой — обновит.")
            Button("Запустить с установочным диском") { manager.start(.provision) }
                .disabled(manager.settingsLocked || !profile.installed(.desktop))
        }
    }

    @ViewBuilder private var network: some View {
        Panel("Выход в интернет", "network") {
            Picker("", selection: $profile.mode) {
                ForEach(NetworkMode.allCases) { mode in Text(mode.title).tag(mode) }
            }.pickerStyle(.segmented).labelsHidden().disabled(manager.settingsLocked)
            Hint(route)
            if profile.mode == .protected {
                Hint("Перед запуском и во время работы шлюз проверяет DNS через VPN. Доступны TCP по IPv4 и DNS. UDP, QUIC и IPv6 заблокированы.")
            }
        }
        if profile.mode == .protected {
            VPNView(profile: $profile, manager: manager).disabled(manager.settingsLocked)
        }
    }

    private var journal: some View {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = manager.events.reversed().filter { query.isEmpty || $0.target.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 10) {
            HStack {
                TextField("Поиск по домену или адресу", text: $filter).textFieldStyle(.roundedBorder)
                Button("Очистить") { manager.events = []; filter = "" }.disabled(manager.events.isEmpty)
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
