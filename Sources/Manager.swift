import AppKit
import Virtualization

enum Page: String, CaseIterable, Identifiable {
    case overview = "Обзор", sharing = "Папки и окна", network = "Сеть", files = "Файлы", events = "Журнал"
    var id: String { rawValue }
}

@MainActor
final class Manager: NSObject, ObservableObject, NSApplicationDelegate, @preconcurrency VZVirtualMachineDelegate {
    private let fm = FileManager.default
    private let catalog = Profile.library.appendingPathComponent("Profiles.json")
    private var network: Network?
    private var router: Router?
    private var ownedImage: URL?
    private var scratch: URL?
    private var download: URLSessionDownloadTask?
    private var canSave = true
    let bridge = Bridge()
    @Published var profiles: [Profile] = [] { didSet { save() } }
    @Published var selected: UUID? {
        didSet {
            if selected != oldValue {
                clearImage()
                vpnCheck = nil
                refreshStorage()
            }
        }
    }
    @Published var bases = [SystemBase]()
    @Published var usage: DiskUsage?
    @Published var baseUsage: DiskUsage?
    @Published var legacyUsage: DiskUsage?
    @Published var page = Page.overview
    @Published var creating = false
    @Published var choosingWindow = false
    @Published var error: String?
    @Published var activity: String?
    @Published var progress: Progress?
    @Published private(set) var ipsw: URL?
    @Published var machines: [Role: VZVirtualMachine] = [:]
    @Published var viewing: Role?
    @Published var launch: Launch?
    @Published var events: [Event] = []
    @Published var networkFailed = false
    @Published var tunnelOnline = false
    @Published var vpnCheck: String?

    var profile: Profile? { profiles.first { $0.id == selected } }
    var running: Bool { !machines.isEmpty }
    var blocked: Bool { networkFailed || (running && launch == .desktop && profile?.mode == .protected && !tunnelOnline) }
    var locked: Bool { running || activity != nil }
    var status: String {
        if let activity { return activity }
        if networkFailed { return "Сетевой канал остановлен" }
        if launch == .provision { return "Настройка macOS · без сети" }
        if running && profile?.mode == .protected {
            return tunnelOnline ? "VPN · туннель проверен" : "Сеть заблокирована · повторная проверка VPN"
        }
        if running { return profile?.mode.title ?? "Запущено" }
        return "Выключено"
    }

    override init() {
        super.init()
        do {
            try fm.createDirectory(at: Profile.library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if fm.fileExists(atPath: catalog.path) {
                profiles = try JSONDecoder().decode([Profile].self, from: Data(contentsOf: catalog))
                selected = profiles.first?.id
                if selected != nil && usage == nil { refreshStorage() }
            }
        } catch {
            canSave = false
            self.error = "Не удалось открыть библиотеку. Изменения не будут сохранены. \(error.localizedDescription)"
        }
    }

    private func save() {
        guard canSave else { return }
        do { try JSONEncoder().encode(profiles).write(to: catalog, options: .atomic) }
        catch { self.error = error.localizedDescription }
    }

    func add(_ profile: Profile) {
        guard !locked, canSave else { return }
        do {
            try fm.createDirectory(at: profile.location, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.requireCloning(profile.location)
            try fm.createDirectory(at: profile.root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            events = []
            profiles.append(profile)
            selected = profile.id
            page = .overview
        } catch { self.error = error.localizedDescription }
    }

    func remove(_ profile: Profile) {
        guard !locked else { return }
        do {
            try fm.trashItem(at: profile.root, resultingItemURL: nil)
            for item in profile.vpn?.profiles ?? [] {
                do { try VPNSecret.remove(item.id) }
                catch { self.error = "Осталась запись VPN в Связке ключей. " + error.localizedDescription }
            }
            events = []
            profiles.removeAll { $0.id == profile.id }
            selected = profiles.first?.id
        } catch { self.error = error.localizedDescription }
    }

    private var protectedLocations: [URL] {
        profiles.flatMap { [$0.root, SystemBase.folder($0.location)] } + [ipsw].compactMap { $0 }
    }

    func validate(_ profile: Profile) throws {
        _ = try profile.shares(protecting: protectedLocations)
    }

    private static func requireCloning(_ url: URL) throws {
        let volume = try url.resourceValues(forKeys: [.volumeSupportsFileCloningKey, .volumeSupportsSparseFilesKey])
        guard volume.volumeSupportsFileCloning == true, volume.volumeSupportsSparseFiles == true else {
            throw CageError("Для разреженных дисков и клонов нужен том APFS.")
        }
    }

    func refreshStorage() {
        guard let profile else {
            bases = []
            usage = nil
            baseUsage = nil
            legacyUsage = nil
            return
        }
        let desktop = profile.directory(.desktop)
        usage = DiskUsage.measure(profile.root)
        bases = SystemBase.discover(profile)
        baseUsage = nil
        if let source = try? MachineInfo.read(desktop).baseID, let base = bases.first(where: { $0.id == source }) {
            baseUsage = DiskUsage.measure(base.directory)
        }
        legacyUsage = profile.installed(.gateway) ? DiskUsage.measure(profile.directory(.gateway)) : nil
    }

    // Only delete files downloaded by this process. Never infer ownership from
    // an extension, a user-supplied path, or a previous version's cache name.
    private func clearImage() {
        if let file = ownedImage, fm.fileExists(atPath: file.path) {
            do { try fm.removeItem(at: file) }
            catch { self.error = "Не удалось удалить временный IPSW. " + file.path }
        }
        ownedImage = nil
        ipsw = nil
    }

    func chooseImage(_ url: URL) {
        guard !locked, url != ipsw else { return }
        clearImage()
        ipsw = url
    }

    func downloadImage() {
        guard !locked, let profile else { return }
        clearImage()
        activity = "Поиск совместимой macOS…"
        Task {
            do {
                let image = try await VZMacOSRestoreImage.latestSupported
                if bases.contains(where: { $0.build == image.buildVersion }) {
                    finishActivity()
                    error = "Эта сборка macOS уже доступна. Выберите её в списке баз."
                    return
                }
                let parent = SystemBase.folder(profile.location)
                guard parent.resolvingSymlinksInPath().path == parent.standardizedFileURL.path else {
                    throw CageError("Папка баз не должна быть символической ссылкой.")
                }
                try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let url = parent.appendingPathComponent(".Restore-" + UUID().uuidString + ".ipsw")
                let task = URLSession.shared.downloadTask(with: image.url) { [weak self] local, response, error in
                    var issue = error?.localizedDescription
                    if let local, let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) {
                        do { try FileManager.default.moveItem(at: local, to: url) }
                        catch { issue = error.localizedDescription }
                    } else if issue == nil { issue = "Не удалось загрузить IPSW с сервера Apple." }
                    DispatchQueue.main.async { [weak self, issue] in
                        guard let self else { return }
                        self.download = nil
                        self.finishActivity()
                        if let issue { self.error = issue }
                        else {
                            self.ownedImage = url
                            self.ipsw = url
                        }
                    }
                }
                activity = "Загрузка macOS с сервера Apple…"
                download = task
                progress = task.progress
                task.resume()
            } catch { finishActivity(); self.error = error.localizedDescription }
        }
    }

    func cancel() {
        if let download { download.cancel() }
        else { progress?.cancel() }
    }

    private func finishActivity() {
        activity = nil
        progress = nil
        refreshStorage()
    }

    func install(base: SystemBase? = nil) {
        guard !locked, let profile, !profile.installed(.desktop) else { return }
        activity = "Подготовка диска…"
        Task {
            defer { finishActivity() }
            do {
                try Self.requireCloning(profile.location)
                guard VZVirtualMachine.isSupported else { throw CageError("Виртуализация недоступна на этом Mac.") }
                if let base {
                    try base.provision(profile)
                } else if let ipsw {
                    let image = try await VZMacOSRestoreImage.image(from: ipsw)
                    activity = "Установка чистой базы macOS…"
                    try await Machine.install(profile: profile, image: image) { self.progress = $0 }
                } else { throw CageError("Выберите IPSW или готовую базу.") }
                clearImage()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func startVPN(_ profile: Profile, mac: String) async throws -> Network {
        guard let active = profile.vpn?.active else { throw CageError("Выберите профиль VPN.") }
        let vpn = try VPNConnection(profile: active)
        let network = Network()
        self.network = network
        network.onFailure = { [weak self] in self?.disconnect() }
        network.onState = { [weak self] online in self?.tunnelOnline = online }
        network.onEvents = { [weak self] batch in
            guard let self else { return }
            self.events = Array((self.events + batch).suffix(1000))
        }
        try network.prepareGateway(vpn, adapter: profile.adapter)
        activity = "Запуск VPN-шлюза…"
        let router = Router()
        self.router = router
        router.onFailure = { [weak self] in self?.disconnect() }
        try await router.start(connection: vpn, network: network)
        activity = "Проверка DNS через VPN…"
        try await network.startLink(mac: mac)
        guard !networkFailed, network.online else { throw CageError("Туннель недоступен. Выход заблокирован.") }
        return network
    }

    func checkVPN() {
        guard !locked, let profile, profile.mode == .protected else { return }
        events = []
        vpnCheck = nil
        activity = "Проверка профиля…"
        Task {
            defer { cleanup(); activity = nil }
            do {
                let network = try await startVPN(profile, mac: VZMACAddress.randomLocallyAdministered().string)
                vpnCheck = "VPN работает через \(network.uplink). Получен DNS-ответ через туннель. Проверка завершена, шлюз выключен."
            } catch { self.error = error.localizedDescription }
        }
    }

    func start(_ action: Launch) {
        guard !locked, let profile else { return }
        vpnCheck = nil
        launch = action
        activity = "Подготовка системы…"
        networkFailed = false
        tunnelOnline = false
        events = []
        Task {
            defer { finishActivity() }
            do {
                let directory = profile.directory(.desktop)
                let info = try MachineInfo.read(directory)
                var interfaces = [VZNetworkDeviceConfiguration]()
                if action == .desktop && profile.mode == .protected {
                    let network = try await startVPN(profile, mac: info.mac)
                    interfaces = network.interfaces(for: .desktop)
                    guard interfaces.count == 1 else { throw CageError("Отсутствует VPN-канал.") }
                }
                let shares = action == .desktop ? try profile.shares(protecting: protectedLocations) : [:]
                var media: URL?
                if action != .desktop {
                    activity = "Создание установочного диска…"
                    let dir = profile.root.appendingPathComponent("Media-" + UUID().uuidString)
                    scratch = dir
                    media = try await Task.detached { try Media.build(profile, in: dir) }.value
                }
                activity = "Запуск рабочей macOS…"
                let vm = try Machine.make(profile: profile, info: info, directory: directory,
                                          interfaces: interfaces, folders: shares, media: media,
                                          integration: action == .desktop && profile.integration)
                vm.delegate = self
                machines[.desktop] = vm
                try await vm.start()
                guard machines[.desktop] === vm else { throw CageError("Запуск прерван.") }
                bridge.attach(vm)
                viewing = .desktop
            } catch {
                network?.close()
                for vm in Array(machines.values) {
                    if vm.canStop { try? await vm.stop() }
                    if vm.state == .stopped || vm.state == .error { ended(vm) }
                }
                if !running { cleanup() }
                self.error = error.localizedDescription
            }
        }
    }

    func stop(force: Bool = false) {
        guard running, activity == nil else { return }
        activity = "Выключение…"
        Task {
            defer { finishActivity() }
            for vm in Array(machines.values) {
                do {
                    if force {
                        if vm.canStop { try await vm.stop() }
                        if vm.state == .stopped || vm.state == .error { ended(vm) }
                    } else if vm.canRequestStop { try vm.requestStop() }
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    private func disconnect() {
        guard !networkFailed else { return }
        networkFailed = true
        tunnelOnline = false
        network?.close()
        router?.close()
        error = "Сетевой модуль остановлен. Сеть отключена до перезапуска контейнера."
    }

    private func cleanup() {
        network?.close()
        network = nil
        router?.close()
        router = nil
        bridge.detach()
        choosingWindow = false
        launch = nil
        viewing = nil
        networkFailed = false
        tunnelOnline = false
        if let scratch { try? fm.removeItem(at: scratch) }
        scratch = nil
        refreshStorage()
    }

    private func ended(_ vm: VZVirtualMachine) {
        guard let role = machines.first(where: { $0.value === vm })?.key else { return }
        machines[role] = nil
        if role == .desktop { bridge.detach() }
        if viewing == role { viewing = machines.keys.first }
        if !running { cleanup() }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) { ended(virtualMachine) }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        ended(virtualMachine)
        self.error = error.localizedDescription
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice,
                        attachmentWasDisconnectedWithError error: Error) { disconnect() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if locked {
            error = "Перед выходом завершите операцию и выключите рабочую macOS."
            showMain()
            return .terminateCancel
        }
        clearImage()
        return .terminateNow
    }

    func showMain() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier?.rawValue == "manager" }?.makeKeyAndOrderFront(nil)
    }
}
