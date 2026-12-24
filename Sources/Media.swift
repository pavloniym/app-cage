import Foundation

enum Media {
    /// Build a disconnected read-only volume. The VM never sees the source paths.
    static func build(_ profile: Profile, in scratch: URL, componentOnly: Bool) throws -> URL {
        let fm = FileManager.default
        let source = scratch.appendingPathComponent("Source")
        // For an HFS-only image makehybrid appends .dmg even to a name ending in .iso.
        let image = scratch.appendingPathComponent("Install.dmg")
        try fm.createDirectory(at: source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: source) }
        if profile.integration {
            guard let agent = Bundle.main.url(forAuxiliaryExecutable: "CageGuest") else {
                throw CageError("Не найден гостевой компонент.")
            }
            try fm.copyItem(at: agent, to: source.appendingPathComponent("CageGuest"))
        }
        let command = source.appendingPathComponent("Install.command")
        try script(profile, componentOnly: componentOnly).write(to: command, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-hfs", "-hfs-volume-name", "Install",
                                    "-o", image.path, source.path])
        guard fm.fileExists(atPath: image.path) else { throw CageError("Не создан образ Install.dmg.") }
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

    private static func script(_ profile: Profile, componentOnly: Bool) throws -> String {
        var lines = ["#!/bin/zsh", "set -eu", "cd -- \"${0:A:h}\""]
        if componentOnly {
            lines.append("echo 'Installing App Cage Coherence for the current guest user.'")
        } else {
            guard Profile.locales.contains(profile.language), TimeZone(identifier: profile.timeZone) != nil else {
                throw CageError("Проверьте язык и часовой пояс.")
            }
            let lang = profile.language.replacingOccurrences(of: "_", with: "-")
            lines += [
                "echo 'Applying language, time zone and guest integration settings.'",
                "/usr/bin/sudo -v",
                "/usr/bin/defaults write -g AppleLanguages -array \(quoted(lang))",
                "/usr/bin/defaults write -g AppleLocale -string \(quoted(profile.language))",
                "/usr/bin/sudo /usr/sbin/systemsetup -settimezone \(quoted(profile.timeZone))"
            ]
        }
        lines += [
            "/bin/mkdir -p \"$HOME/Library/LaunchAgents\"",
            "/bin/rm -f \"$HOME/Library/LaunchAgents/local.workspace.primary.plist\"",
            "bridge=\"$HOME/Library/LaunchAgents/local.workspace.bridge.plist\"",
            "binary=\"$HOME/Library/Application Support/App Cage/CageGuest\"",
            "/bin/rm -f \"$bridge\" \"$binary\""
        ]
        if profile.integration {
            lines += [
                "/bin/mkdir -p \"$HOME/Library/Application Support/App Cage\"",
                // Do not copy the HFS volume's FinderInfo onto the signed executable.
                "/bin/cp -X ./CageGuest \"$binary\"",
                "/bin/chmod 755 \"$binary\"",
                "/usr/bin/codesign --verify --strict \"$binary\"",
                "/usr/bin/plutil -create xml1 \"$bridge\"",
                "/usr/bin/plutil -insert Label -string local.workspace.bridge \"$bridge\"",
                "/usr/bin/plutil -insert Program -string \"$binary\" \"$bridge\"",
                "/usr/bin/plutil -insert KeepAlive -bool YES \"$bridge\""
            ]
        }
        lines.append("echo 'Done. Shut down this Mac and start the regular session.'")
        return lines.joined(separator: "\n") + "\n"
    }
}
