import SwiftUI
import UniformTypeIdentifiers

struct Detail: View {
    @Binding var profile: Profile
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge
    @State private var direct = false
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            header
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
                        else { GuestFiles(bridge: bridge, active: manager.running, integrated: profile.integration) }
                    }
                    .frame(width: area.size.width, height: area.size.height)
                }
            default:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch manager.page {
                        case .overview: overview
                        case .applications: applications
                        case .network: network
                        default: EmptyView()
                        }
                    }.padding(26)
                }.id(manager.page)
            }
        }
        .alert("Запустить с прямым доступом?", isPresented: $direct) {
            Button("Отмена", role: .cancel) {}
            Button("Запустить напрямую") { manager.start(.desktop) }
        } message: { Text("Рабочие приложения получат выход в интернет без защиты VPN.") }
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
                    Circle().fill(manager.networkFailed ? .orange : manager.running ? Color.accent : .secondary).frame(width: 7, height: 7)
                    Text(manager.status).lineLimit(1)
                    if !manager.running { Text("·  \(profile.cores) CPU  ·  \(profile.ram) ГиБ RAM") }
                }.font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if manager.running {
                ForEach(Role.allCases) { role in
                    if manager.machines[role] != nil {
                        Button { manager.viewing = role } label: { Label(role == .desktop ? "Экран" : "Шлюз", systemImage: role.icon) }
                    }
                }
                Button { manager.stop() } label: { Image(systemName: "power") }.help("Запросить выключение")
            } else {
                Button {
                    if profile.mode == .direct { direct = true }
                    else { manager.start(.desktop) }
                } label: { Label("Запустить", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(manager.locked || !profile.installed(.desktop) ||
                          (profile.mode == .protected && profile.vpn?.active == nil))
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
            Hint("Язык и часовой пояс применит Install.command внутри рабочей macOS. Отключите автоматический выбор часового пояса в гостевой системе.")
        }.disabled(manager.locked)
        shares
    }

    private var route: String {
        switch profile.mode {
        case .offline: return "Сетевой адаптер отключён. Общие папки доступны только по вашему выбору."
        case .direct: return "Прямой доступ к публичным IPv4 по TCP через сеть Mac. Без защиты VPN."
        case .protected: return "Приложения  →  приватный канал  →  Linux с Xray  →  разрешённый VPN-сервер"
        }
    }

    private var shares: some View {
        Panel("Общие папки", "folder") {
            Hint("Доступ выдаётся всем приложениям рабочей macOS. Изменения в режиме записи сразу затронут файлы на Mac.")
            ForEach($profile.folders) { $folder in
                HStack {
                    Text(folder.url.path).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Toggle("Только чтение", isOn: $folder.readOnly)
                    Button { let id = folder.id; profile.folders.removeAll { $0.id == id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                }
            }
            Button("Добавить папку…") {
                guard let url = chooseFolder() else { return }
                do {
                    var copy = profile
                    copy.folders.append(try Folder(url))
                    try manager.validate(copy)
                    profile = copy
                } catch { manager.error = error.localizedDescription }
            }
        }.disabled(manager.locked)
    }

    @ViewBuilder private var applications: some View {
        Panel("Приложения рабочей системы", "square.grid.2x2") {
            Hint("На установочный диск попадут только выбранные пакеты .app. Учётные записи, настройки и данные приложений с Mac не переносятся.")
            ForEach(profile.applications, id: \.self) { file in
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: file.path)).resizable().frame(width: 36, height: 36)
                    VStack(alignment: .leading) {
                        Text(file.deletingPathExtension().lastPathComponent).fontWeight(.medium)
                        Text(file == profile.applications.first ? "Основное" : file.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let vm = manager.machines[.desktop], bridge.connected {
                        Button("Открыть в окне") { bridge.show(file, on: vm) }.disabled(bridge.busy)
                    } else if !manager.locked {
                        if file != profile.applications.first {
                            Button("Сделать основным") { profile.applications = [file] + profile.applications.filter { $0 != file } }
                        }
                        Button { profile.applications.removeAll { $0 == file } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                    }
                }
            }
            HStack {
                Button("Добавить приложения…") {
                    for app in chooseApps(multiple: true) where !profile.applications.contains(app) { profile.applications.append(app) }
                }
                Toggle("Открывать основное при входе", isOn: $profile.autostart).disabled(profile.applications.isEmpty)
            }.disabled(manager.locked)
            Hint("Удаление из списка не стирает установленную копию. Удалите её в Finder гостевой macOS.")
        }
        Panel("Окна и файлы", "macwindow.on.rectangle") {
            Toggle("Включить гостевой компонент", isOn: $profile.integration).toggleStyle(.switch).disabled(manager.locked)
            Hint("Включает просмотр файлов и отдельные окна с общей гостевой графикой. Компонент виден внутри VM. При выключенной опции канал связи не создаётся.")
            if manager.running {
                Label(bridge.connected ? "Компонент подключён" : "Компонент не подключён",
                      systemImage: bridge.connected ? "checkmark.circle" : "circle.dotted")
                if let message = bridge.message { Hint(message) }
            }
        }
        Panel("Применение настроек", "opticaldisc") {
            Text("1. Запустите рабочую macOS с установочным диском без сети и общих папок.\n2. Внутри неё откройте Finder → Install → Install.command. Введите пароль гостевой учётной записи.\n3. Выключите гостевую систему. Для обычной работы нажмите «Запустить».")
                .font(.callout).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
            Button("Запустить с установочным диском") { manager.start(.provision) }
                .buttonStyle(.borderedProminent).disabled(manager.locked || !profile.installed(.desktop))
        }
    }

    @ViewBuilder private var network: some View {
        Panel("Выход в интернет", "network") {
            Picker("", selection: $profile.mode) {
                ForEach(NetworkMode.allCases) { mode in Text(mode.title).tag(mode) }
            }.pickerStyle(.segmented).labelsHidden().disabled(manager.locked)
            Hint(route)
            Hint("Для рабочей macOS доступны TCP по IPv4 и DNS через TCP к 1.1.1.1. IPv6, QUIC и прочий UDP закрыты. Сетевой режим меняется после выключения.")
        }
        if profile.mode == .protected {
            VPNView(profile: $profile).disabled(manager.locked)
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
                case "connected": Text("Открыто").foregroundStyle(Color.accent)
                case "resolved": Text("IPv4 получен").foregroundStyle(Color.accent)
                case "blocked": Text("Запрещено").foregroundStyle(.orange)
                default: Text("Не удалось").foregroundStyle(.orange)
                }
            }.width(114)
        }
    }
}
