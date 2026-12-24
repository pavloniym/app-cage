import Foundation

extension Agent {
    static func writableFiles() throws -> Response {
        let tool = Process()
        let pipe = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        tool.arguments = ["-nP", "+c", "0", "-u", String(getuid()), "-Fpcfatn"]
        tool.standardOutput = pipe
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard !data.isEmpty || tool.terminationStatus == 0 else { throw CocoaError(.fileReadNoPermission) }
        var pid = "", process = "", access = "", type = ""
        var result = [String: Writer]()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let value = String(line.dropFirst())
            switch line.first {
            case "p": pid = value
            case "c": process = value
            case "f": access = ""; type = ""
            case "a": access = value
            case "t": type = value
            case "n":
                guard type == "REG", access == "w" || access == "u", value.hasPrefix("/") else { continue }
                let writer = Writer(pid: pid, command: process, path: value)
                result[writer.id] = writer
            default: break
            }
        }
        let sorted = result.values.sorted { ($0.command, $0.path) < ($1.command, $1.path) }
        return Response(writers: sorted)
    }
}
