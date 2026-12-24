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
    private var stateObserver: NSKeyValueObservation?
    private var shutdownWait: Task<Void, Never>?
    private var storageTask: Task<Void, Never>?
    private var storageCache = [UUID: StorageSnapshot]()
    private var pendingSave: Task<Void, Never>?
    let bridge = Bridge()
    @Published var profiles: [Profile] = [] {
        didSet {
            guard profiles != oldValue else { return }
            // Only typing a name is debounced. Changes to permissions and VPN persist immediately.
            if let index = profiles.firstIndex(where: { $0.id == selected }), profiles.count == oldValue.count,
               profiles[index].name != oldValue[index].name {
                var previous = oldValue
                previous[index].name = profiles[index].name
                if previous == profiles { scheduleSave(); return }
            }
            save()
        }
    }
    @Published var selected: UUID? {
        didSet {
            if selected != oldValue {
                clearImage()
                vpnCheck = nil
                storage = selected.flatMap { storageCache[$0] }
                refreshStorage(reuseRecent: true)
            }
        }
    }
    @Published private(set) var storage: StorageSnapshot?
    @Published private(set) var installed = false
    @Published private(set) var sleepingIDs = Set<UUID>()
    @Published var page = Page.overview
    @Published var creating = false
    @Published var coherenceSheet: CoherenceSheet?
    @Published var confirmingPowerOff = false
    @Published private(set) var shutdownRequested = false
    @Published private(set) var sleepRestriction: String?
    @Published var error: String?
    @Published var activity: String?
    @Published var progress: Progress?
    @Published private(set) var ipsw: URL?
    @Published var machines: [Role: VZVirtualMachine] = [:]
    @Published var viewing: Role?
    @Published var launch: Launch?
    @Published var journal = NetworkJournal()
    @Published var networkFailed = false
    @Published var tunnelOnline = false
    @Published var vpnCheck: String?

    var profile: Profile? { profiles.first { $0.id == selected } }
    var running: Bool { !machines.isEmpty }
    var blocked: Bool { networkFailed || (running && launch == .desktop && profile?.mode == .protected && !tunnelOnline) }
    var locked: Bool { running || activity != nil }
    var sleeping: Bool { !running && selected.map(sleepingIDs.contains) == true }
    var settingsLocked: Bool { locked || sleeping }
    var desktop: VZVirtualMachine? { machines[.desktop] }
    var canPause: Bool { activity == nil && !shutdownRequested && !bridge.busy && desktop?.canPause == true }
    var canResume: Bool { activity == nil && desktop?.canResume == true }
    var canSleep: Bool { sleepRestriction == nil && (canPause || canResume) }
    var canShutDown: Bool { activity == nil && !shutdownRequested && desktop?.canRequestStop == true }
    var canForce: Bool { activity == nil && desktop?.canStop == true }
    var canOpenWindows: Bool { desktop?.state == .running && activity == nil && !shutdownRequested && bridge.connected }

    var power: PowerState {
        guard let desktop else {
            if launch != nil { return sleeping ? .restoring : .starting }
            return sleeping ? .sleeping : .off
        }
        switch desktop.state {
        case .running: return shutdownRequested ? .requested : .running
        case .starting: return .starting
        case .stopped: return .off
        case .pausing: return .pausing
        case .paused: return .paused
        case .resuming: return .resuming
        case .saving: return .saving
        case .restoring: return .restoring
        case .stopping: return .shuttingDown
        case .error: return .failed
        @unknown default: return .unknown
        }
    }

    var networkStatus: String {
        if networkFailed { return "Сетевой канал остановлен" }
        if launch == .provision || launch == .coherence { return "Установка · без сети" }
        if running && profile?.mode == .protected {
            return tunnelOnline ? "VPN подключён" : "Сеть заблокирована"
        }
        return running ? "Без сети" : "Сеть отключена"
    }

    func openCoherence(editing: Bool = false) {
        viewing = nil
        guard canOpenWindows, let profile else { page = .sharing; return }
        coherenceSheet = editing || profile.selectedApps.isEmpty ? .choose : .launch
    }

    func selectCoherenceApps(_ apps: [GuestApp], for id: UUID) {
        guard id == selected, let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let current = profiles[index].selectedApps
        let known = Set(current + (canOpenWindows ? bridge.catalog ?? [] : []))
        var seen = Set<String>()
        let selection = apps.filter { known.contains($0) && seen.insert($0.path).inserted }
        guard current != selection else { return }
        profiles[index].coherenceApps = selection
        if running { bridge.select(selection) }
    }

    func launchCoherence(_ app: GuestApp) {
        guard canOpenWindows, !bridge.busy, let desktop, let profile, profile.selectedApps.contains(app) else { return }
        coherenceSheet = nil
        viewing = nil
        bridge.show(app, on: desktop, container: profile.name)
    }

    override init() {
        super.init()
        do {
            try fm.createDirectory(at: Profile.library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if fm.fileExists(atPath: catalog.path) {
                profiles = try JSONDecoder().decode([Profile].self, from: Data(contentsOf: catalog))
                sleepingIDs = Set(profiles.filter(\.sleeping).map(\.id))
                selected = profiles.first?.id
                if selected != nil && storageTask == nil { refreshStorage() }
            }
        } catch {
            canSave = false
            self.error = "Не удалось открыть библиотеку. Изменения не будут сохранены. \(error.localizedDescription)"
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { self?.save() }
        }
    }

    private func save() {
        pendingSave?.cancel()
        pendingSave = nil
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
            journal = NetworkJournal()
            profiles.append(profile)
            selected = profile.id
            page = .overview
        } catch { self.error = error.localizedDescription }
    }

    func remove(_ profile: Profile) {
        guard !locked, !profile.sleeping else { return }
        do {
            try fm.trashItem(at: profile.root, resultingItemURL: nil)
            for item in profile.vpn?.profiles ?? [] {
                do { try VPNSecret.remove(item.id) }
                catch { self.error = "Осталась запись VPN в Связке ключей. " + error.localizedDescription }
            }
            journal = NetworkJournal()
            profiles.removeAll { $0.id == profile.id }
            storageCache[profile.id] = nil
            sleepingIDs.remove(profile.id)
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

    func refreshStorage(reuseRecent: Bool = false) {
        storageTask?.cancel()
        storageTask = nil
        guard let profile else { installed = false; storage = nil; return }
        let present = profile.installed(.desktop)
        if installed != present { installed = present }
        if profile.sleeping != sleepingIDs.contains(profile.id) {
            if profile.sleeping { sleepingIDs.insert(profile.id) }
            else { sleepingIDs.remove(profile.id) }
        }
        if reuseRecent, let storage, (storage.info != nil) == present,
           Date().timeIntervalSince(storage.measuredAt) < 60 { return }
        storageTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let scan = Task.detached(priority: .utility) { StorageSnapshot(profile) }
            let report = await withTaskCancellationHandler(operation: { await scan.value }, onCancel: { scan.cancel() })
            guard !Task.isCancelled, let self, self.selected == profile.id else { return }
            self.storageCache[profile.id] = report
            self.storage = report
            self.storageTask = nil
        }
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
                if storage?.bases.contains(where: { $0.build == image.buildVersion }) == true {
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
    }

    func install(base: SystemBase? = nil) {
        guard !settingsLocked, let profile, !profile.installed(.desktop) else { return }
        activity = "Подготовка диска…"
        Task {
            defer { finishActivity(); refreshStorage() }
            do {
                try Self.requireCloning(profile.location)
                guard VZVirtualMachine.isSupported else { throw CageError("Виртуализация недоступна на этом Mac.") }
                if let base {
                    try await Task.detached(priority: .userInitiated) { try base.provision(profile) }.value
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
        let vpn = try await Task.detached(priority: .userInitiated) { try VPNConnection(profile: active) }.value
        let network = Network()
        self.network = network
        network.onFailure = { [weak self] in self?.disconnect() }
        network.onState = { [weak self] online in self?.tunnelOnline = online }
        network.onEvents = { [journal] batch in journal.append(batch) }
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
        guard !settingsLocked, let profile, profile.mode == .protected else { return }
        journal = NetworkJournal()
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
        guard !locked, let profile, profile.installed(.desktop) else { return }
        let restore = profile.sleeping
        guard !restore || action == .desktop else { return }
        guard action != .coherence || profile.integration else { return }
        vpnCheck = nil
        launch = action
        activity = "Подготовка системы…"
        networkFailed = false
        tunnelOnline = false
        journal = NetworkJournal()
        Task {
            defer { finishActivity() }
            do {
                let directory = profile.directory(.desktop)
                let locations = protectedLocations
                let (info, shares) = try await Task.detached(priority: .userInitiated) {
                    let info = try MachineInfo.read(directory)
                    let shares = action == .desktop ? try profile.shares(protecting: locations) : [:]
                    return (info, shares)
                }.value
                var interfaces = [VZNetworkDeviceConfiguration]()
                if action == .desktop && profile.mode == .protected {
                    let network = try await startVPN(profile, mac: info.mac)
                    interfaces = network.interfaces(for: .desktop)
                    guard interfaces.count == 1 else { throw CageError("Отсутствует VPN-канал.") }
                }
                var media: URL?
                if action != .desktop {
                    activity = "Создание установочного диска…"
                    let dir = profile.root.appendingPathComponent("Media-" + UUID().uuidString)
                    scratch = dir
                    media = try await Task.detached {
                        try Media.build(profile, in: dir, componentOnly: action == .coherence)
                    }.value
                }
                activity = restore ? "Восстановление сеанса…" : "Запуск рабочей macOS…"
                let config = try Machine.configuration(profile: profile, info: info, directory: directory,
                                                       interfaces: interfaces, folders: shares, media: media,
                                                       integration: action == .desktop && profile.integration)
                if action != .desktop {
                    sleepRestriction = "Сон недоступен с установочным диском. Завершите настройку и выключите macOS."
                } else {
                    do { try config.validateSaveRestoreSupport() }
                    catch {
                        if restore { throw error }
                        sleepRestriction = "Сон недоступен с текущими устройствами. " + error.localizedDescription
                    }
                }
                let vm = VZVirtualMachine(configuration: config)
                vm.delegate = self
                stateObserver = vm.observe(\.state, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor in self?.objectWillChange.send() }
                }
                machines[.desktop] = vm
                if restore {
                    try await vm.restoreMachineStateFrom(url: profile.sleepFile)
                    guard desktop === vm, vm.canResume else { throw CageError("Сеанс не восстановлен.") }
                    // A saved memory image must never be replayed against a disk that has advanced.
                    try fm.removeItem(at: profile.sleepFile)
                    do { try await vm.resume() }
                    catch {
                        viewing = .desktop
                        self.error = "Сеанс восстановлен на паузе. Нажмите «Продолжить». " + error.localizedDescription
                        return
                    }
                } else {
                    try await vm.start()
                }
                guard machines[.desktop] === vm else { throw CageError("Запуск прерван.") }
                bridge.attach(vm, apps: profile.selectedApps)
                viewing = .desktop
            } catch {
                network?.close()
                for vm in Array(machines.values) {
                    if vm.canStop { try? await vm.stop() }
                    if vm.state == .stopped || vm.state == .error { ended(vm) }
                }
                if !running { cleanup() }
                self.error = (restore && profile.sleeping ? "Сеанс сохранён на диске. Пробуждение не удалось. " : "") + error.localizedDescription
            }
        }
    }

    func pause() {
        guard canPause, let vm = desktop else { return }
        activity = "Приостановка…"
        Task {
            defer { activity = nil }
            do {
                try await vm.pause()
                if desktop === vm { bridge.detach(); coherenceSheet = nil }
            } catch { self.error = error.localizedDescription }
        }
    }

    func resume() {
        guard canResume, let vm = desktop, let profile else { return }
        activity = "Возобновление…"
        Task {
            defer { activity = nil }
            do {
                if profile.sleeping { try fm.removeItem(at: profile.sleepFile) }
                try await vm.resume()
                if desktop === vm { bridge.attach(vm, apps: profile.selectedApps) }
            } catch { self.error = error.localizedDescription }
        }
    }

    func sleep() {
        guard canSleep, let vm = desktop, let profile, !profile.sleeping else { return }
        let tmp = profile.directory(.desktop).appendingPathComponent(".Sleep-\(UUID().uuidString).vzvmsave")
        activity = "Сохранение сеанса на диск…"
        Task {
            defer { finishActivity() }
            do {
                if vm.canPause { try await vm.pause() }
                guard desktop === vm, vm.state == .paused else { throw CageError("Машина не на паузе.") }
                bridge.detach()
                coherenceSheet = nil
                try await vm.saveMachineStateTo(url: tmp)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
                guard desktop === vm, vm.canStop else { throw CageError("Не удалось завершить сеанс.") }
                try fm.moveItem(at: tmp, to: profile.sleepFile)
                try await vm.stop()
                ended(vm)
            } catch {
                try? fm.removeItem(at: tmp)
                let hint = vm.state == .paused ? "Машина осталась на паузе. Нажмите «Продолжить». " : ""
                self.error = "Не удалось перевести машину в сон. " + hint + error.localizedDescription
            }
        }
    }

    func discardSleep() {
        guard !locked, sleeping, let profile else { return }
        do {
            try fm.removeItem(at: profile.sleepFile)
            refreshStorage()
        } catch { self.error = error.localizedDescription }
    }

    func stop(force: Bool = false) {
        guard let vm = desktop else { return }
        if force {
            guard canForce else { return }
            activity = "Отключение питания…"
            Task {
                defer { finishActivity() }
                do {
                    try await vm.stop()
                    ended(vm)
                } catch { self.error = error.localizedDescription }
            }
            return
        }
        guard canShutDown else { return }
        do {
            try vm.requestStop()
            shutdownRequested = true
            shutdownWait = Task { [weak self, weak vm] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self, let vm, self.desktop === vm else { return }
                self.shutdownRequested = false
                self.error = "macOS ещё работает. Проверьте диалоги на экране машины и повторите выключение."
            }
        } catch { self.error = error.localizedDescription }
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
        let hadMachine = launch != nil
        stateObserver = nil
        shutdownWait?.cancel()
        shutdownWait = nil
        shutdownRequested = false
        confirmingPowerOff = false
        sleepRestriction = nil
        network?.close()
        network = nil
        router?.close()
        router = nil
        bridge.detach()
        coherenceSheet = nil
        launch = nil
        viewing = nil
        networkFailed = false
        tunnelOnline = false
        if let scratch { try? fm.removeItem(at: scratch) }
        scratch = nil
        if hadMachine { refreshStorage() }
    }

    private func ended(_ vm: VZVirtualMachine) {
        guard let role = machines.first(where: { $0.value === vm })?.key else { return }
        machines[role] = nil
        if viewing == role { viewing = machines.keys.first }
        if !running { cleanup() }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) { ended(virtualMachine) }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        ended(virtualMachine)
        self.error = error.localizedDescription
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice,
                        attachmentWasDisconnectedWithError error: Error) {
        if desktop === virtualMachine && virtualMachine.state == .running { disconnect() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if locked {
            error = "Перед выходом завершите операцию и переведите машину в сон или выключите её."
            showMain()
            return .terminateCancel
        }
        if pendingSave != nil { save() }
        clearImage()
        return .terminateNow
    }

    func showMain() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier?.rawValue == "manager" }?.makeKeyAndOrderFront(nil)
    }
}
