import Foundation

enum Media {
    /// Build a disconnected read-only volume. The VM never sees the source paths.
    static func build(_ profile: Profile, in scratch: URL) throws -> URL {
        let fm = FileManager.default
        let source = scratch.appendingPathComponent("Source")
        let image = scratch.appendingPathComponent("Install.iso")
        try fm.createDirectory(at: source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: source) }
        let apps = profile.applications
        for app in apps {
            let name = app.lastPathComponent
            let destination = source.appendingPathComponent(name)
            guard app.isFileURL, app.pathExtension.lowercased() == "app", !name.hasPrefix("."),
                  app.resolvingSymlinksInPath().path == app.path,
                  try app.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
                  !fm.fileExists(atPath: destination.path) else {
                throw CageError("Проверьте путь и имя приложения \(name).")
            }
            try run("/usr/bin/ditto", ["--noextattr", "--noacl", "--norsrc", app.path, destination.path])
        }
        if profile.integration {
            guard let agent = Bundle.main.url(forAuxiliaryExecutable: "CageGuest") else {
                throw CageError("Не найден гостевой компонент.")
            }
            try fm.copyItem(at: agent, to: source.appendingPathComponent("CageGuest"))
        }
        let command = source.appendingPathComponent("Install.command")
        try script(profile, apps).write(to: command, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-hfs", "-hfs-volume-name", "Install",
                                    "-o", image.path, source.path])
        guard fm.fileExists(atPath: image.path) else { throw CageError("Не создан образ Install.iso.") }
        return image
    }

    private static func run(_ path: String, _ arguments: [String]) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: path)
        tool.arguments = arguments
        let pipe = Pipe()
        tool.standardError = pipe
        try tool.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        if tool.terminationStatus != 0 {
            throw CageError(String(decoding: data.prefix(1200), as: UTF8.self))
        }
    }

    private static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func script(_ profile: Profile, _ apps: [URL]) throws -> String {
        guard Profile.locales.contains(profile.language), TimeZone(identifier: profile.timeZone) != nil else {
            throw CageError("Проверьте язык и часовой пояс.")
        }
        let lang = profile.language.replacingOccurrences(of: "_", with: "-")
        var lines = [
            "#!/bin/zsh", "set -eu", "cd -- \"${0:A:h}\"",
            "echo 'Applications will be installed in this Mac. Existing copies will be kept.'",
            "/usr/bin/sudo -v"
        ]
        for app in apps {
            let filename = app.lastPathComponent
            let to = quoted("/Applications/" + filename)
            lines.append("if [[ ! -e \(to) && ! -L \(to) ]]; then /usr/bin/sudo /usr/bin/ditto \(quoted("./" + filename)) \(to); fi")
        }
        lines += [
            "/usr/bin/defaults write -g AppleLanguages -array \(quoted(lang))",
            "/usr/bin/defaults write -g AppleLocale -string \(quoted(profile.language))",
            "/usr/bin/sudo /usr/sbin/systemsetup -settimezone \(quoted(profile.timeZone))",
            "agent=\"$HOME/Library/LaunchAgents/local.workspace.primary.plist\"",
            "/bin/mkdir -p \"$HOME/Library/LaunchAgents\"",
            "/bin/rm -f \"$agent\""
        ]
        lines += [
            "bridge=\"$HOME/Library/LaunchAgents/local.workspace.bridge.plist\"",
            "binary=\"$HOME/Library/Application Support/App Cage/CageGuest\"",
            "/bin/rm -f \"$bridge\" \"$binary\""
        ]
        if profile.integration {
            lines += [
                "/bin/mkdir -p \"$HOME/Library/Application Support/App Cage\"",
                "/usr/bin/install -m 755 ./CageGuest \"$binary\"",
                "/usr/bin/plutil -create xml1 \"$bridge\"",
                "/usr/bin/plutil -insert Label -string local.workspace.bridge \"$bridge\"",
                "/usr/bin/plutil -insert Program -string \"$binary\" \"$bridge\"",
                "/usr/bin/plutil -insert KeepAlive -bool YES \"$bridge\""
            ]
        }
        if profile.autostart, let primary = apps.first {
            let plist: [String: Any] = ["Label": "local.workspace.primary", "RunAtLoad": true,
                "ProgramArguments": ["/usr/bin/open", "/Applications/" + primary.lastPathComponent]]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            lines.append("/bin/echo \(quoted(data.base64EncodedString())) | /usr/bin/base64 -D > \"$agent\"")
        }
        lines.append("echo 'Done. Shut down this Mac and start the regular session.'")
        return lines.joined(separator: "\n") + "\n"
    }
}
