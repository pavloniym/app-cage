import Foundation
import Virtualization

@MainActor
enum Machine {
    static func install(profile: Profile, image: VZMacOSRestoreImage,
                        observe: (Progress) -> Void) async throws {
        guard let requirements = image.mostFeaturefulSupportedConfiguration, image.isSupported,
              image.operatingSystemVersion.majorVersion >= 14 else {
            throw CageError("Нужен совместимый образ восстановления macOS 14 или новее.")
        }
        let fm = FileManager.default
        let base = try SystemBase(profile: profile, build: image.buildVersion)
        if base.usable { try base.provision(profile); return }
        let parent = SystemBase.folder(profile.location)
        guard parent.resolvingSymlinksInPath().path == parent.standardizedFileURL.path else {
            throw CageError("Каталог баз не должен быть символической ссылкой.")
        }
        guard !fm.fileExists(atPath: base.directory.path) else {
            throw CageError("Файлы базы не соответствуют этой версии macOS или повреждены. Перезапись запрещена.")
        }
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = parent.appendingPathComponent(".Installing-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let model = requirements.hardwareModel
        let info = MachineInfo(model: model.dataRepresentation, minCPU: requirements.minimumSupportedCPUCount,
                               minMemory: requirements.minimumSupportedMemorySize, version: image.buildVersion)
        _ = try VZMacAuxiliaryStorage(creatingStorageAt: dir.appendingPathComponent("Auxiliary.bin"),
                                      hardwareModel: model, options: [])
        let disk = dir.appendingPathComponent("Disk.raw")
        guard fm.createFile(atPath: disk.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CageError("Не удалось создать виртуальный диск.")
        }
        let file = try FileHandle(forWritingTo: disk)
        try file.truncate(atOffset: UInt64(profile.disk) << 30)
        try file.close()
        let vm = VZVirtualMachine(configuration: try configuration(profile: profile, info: info, directory: dir))
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: image.url)
        observe(installer.progress)
        try await installer.install()
        try JSONEncoder().encode(info).write(to: dir.appendingPathComponent("Machine.json"), options: .atomic)
        try fm.moveItem(at: dir, to: base.directory)
        try base.provision(profile)
    }

    static func configuration(profile: Profile, info: MachineInfo, directory: URL,
                              interfaces: [VZNetworkDeviceConfiguration] = [],
                              folders: [String: VZSharedDirectory] = [:], media: URL? = nil,
                              integration: Bool = false) throws -> VZVirtualMachineConfiguration {
        guard let model = VZMacHardwareModel(dataRepresentation: info.model), model.isSupported,
              let id = VZMacMachineIdentifier(dataRepresentation: info.identity) else {
            throw CageError("Оборудование виртуальной машины несовместимо с этим Mac.")
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = model
        platform.machineIdentifier = id
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: directory.appendingPathComponent("Auxiliary.bin"))

        let config = VZVirtualMachineConfiguration()
        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()
        config.cpuCount = max(info.minCPU, profile.cores)
        config.memorySize = max(info.minMemory, UInt64(profile.ram) << 30)
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 1920, heightInPixels: 1200, pixelsPerInch: 110)]
        config.graphicsDevices = [graphics]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.networkDevices = interfaces
        if integration { config.socketDevices = [VZVirtioSocketDeviceConfiguration()] }
        let disk = try VZDiskImageStorageDeviceAttachment(url: directory.appendingPathComponent("Disk.raw"), readOnly: false)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]
        if let media {
            let image = try VZDiskImageStorageDeviceAttachment(url: media, readOnly: true)
            config.storageDevices.append(VZUSBMassStorageDeviceConfiguration(attachment: image))
        }
        if !folders.isEmpty {
            let device = VZVirtioFileSystemDeviceConfiguration(tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
            device.share = VZMultipleDirectoryShare(directories: folders)
            config.directorySharingDevices = [device]
        }
        try config.validate()
        return config
    }
}
