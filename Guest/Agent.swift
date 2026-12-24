import AppKit
import Darwin

// This executable runs as the interactive user inside the desktop VM only.
// There is no shell command API and no TCP listener.
@main
struct Agent {
    static let fm = FileManager.default

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        while true {
            do { try session() } catch { sleep(3) }
        }
    }

    static func session() throws {
        let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Wire.Failure.closed }
        defer { close(fd) }
        var addr = sockaddr_vm()
        addr.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        addr.svm_family = sa_family_t(AF_VSOCK)
        addr.svm_port = servicePort
        addr.svm_cid = 2
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size))
            }
        }
        guard result == 0 else { throw Wire.Failure.closed }
        let wire = Wire(fd)
        while true {
            try autoreleasepool {
                let request: Request = try wire.receive()
                var started = false
                do {
                    switch request.action {
                    case .browse: try wire.send(list(request.path))
                    case .writers: try wire.send(writableFiles())
                    case .catalog: try wire.send(Response(apps: catalog()))
                    case .open, .bounds: try wire.send(window(request))
                    case .download, .archive: try transfer(request, wire, &started)
                    }
                } catch {
                    if started { throw error }
                    try wire.send(Response(error: error.localizedDescription))
                }
            }
        }
    }

    static func list(_ path: String) throws -> Response {
        let folder = path.isEmpty ? fm.homeDirectoryForCurrentUser : URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let urls = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        let entries = urls.compactMap { url -> Entry? in
            guard let attrs = try? url.resourceValues(forKeys: keys), attrs.isSymbolicLink != true,
                  attrs.isDirectory == true || attrs.isRegularFile == true else { return nil }
            return Entry(path: url.path, folder: attrs.isDirectory == true,
                         size: Int64(attrs.fileSize ?? 0), modified: attrs.contentModificationDate)
        }.sorted { a, b in
            if a.folder != b.folder { return a.folder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return Response(path: folder.path, entries: entries)
    }

    static func transfer(_ request: Request, _ wire: Wire, _ started: inout Bool) throws {
        let source = URL(fileURLWithPath: request.path)
        let attrs = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attrs.isSymbolicLink != true else { throw Wire.Failure.invalid }
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        var file = source
        if request.action == .archive {
            guard attrs.isDirectory == true, source.path != "/", !temp.path.hasPrefix(source.path + "/") else {
                throw Wire.Failure.invalid
            }
            try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            file = temp.appendingPathComponent("Archive.zip")
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            tool.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", source.path, file.path]
            try tool.run()
            tool.waitUntilExit()
            guard tool.terminationStatus == 0 else { throw CocoaError(.fileReadNoPermission) }
        } else if attrs.isRegularFile != true { throw Wire.Failure.invalid }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var left = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        started = true
        try wire.send(Response(length: Int64(left)))
        while left > 0 {
            let bytes = try handle.read(upToCount: Int(min(left, 256 * 1024))) ?? Data()
            guard !bytes.isEmpty else { throw Wire.Failure.closed }
            try wire.write(bytes)
            left -= UInt64(bytes.count)
        }
    }

    private static let roots = ["/Applications", "/Applications/Utilities", "/System/Applications",
                                "/System/Applications/Utilities", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]

    private static func application(_ path: String) -> URL? {
        let url = URL(fileURLWithPath: path)
        guard roots.contains(url.deletingLastPathComponent().path), url.pathExtension.lowercased() == "app",
              !url.lastPathComponent.hasPrefix("."), url.resolvingSymlinksInPath().standardizedFileURL.path == path,
              let bundle = Bundle(url: url), bundle.executableURL != nil else { return nil }
        return url
    }

    private static func catalog() -> [GuestApp] {
        roots.flatMap { root -> [GuestApp] in
            let files = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil,
                                                    options: .skipsHiddenFiles)) ?? []
            return files.compactMap { file in
                guard let url = application(file.path) else { return nil }
                return GuestApp(path: url.path, name: fm.displayName(atPath: url.path))
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func window(_ request: Request) throws -> Response {
        guard let appURL = application(request.path) else { throw CocoaError(.fileNoSuchFile) }
        let path = appURL.path
        if request.action == .open {
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launcher.arguments = [path]
            try launcher.run()
            launcher.waitUntilExit()
            guard launcher.terminationStatus == 0 else { throw CocoaError(.fileNoSuchFile) }
        }
        let screen = CGDisplayBounds(CGMainDisplayID())
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for item in windows {
            guard item[kCGWindowLayer as String] as? Int == 0,
                  let pid = item[kCGWindowOwnerPID as String] as? Int32,
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            let rect = frame.intersection(screen)
            guard rect.width >= 120, rect.height >= 60 else { continue }
            // Never substitute another application's front window.
            guard let app = NSRunningApplication(processIdentifier: pid),
                  app.bundleURL?.resolvingSymlinksInPath().path == path else { return Response() }
            return Response(frame: rect, screen: screen.size)
        }
        return Response()
    }
}
