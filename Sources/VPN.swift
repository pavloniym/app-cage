import Foundation
import Security
import Virtualization

struct VPNProfile: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let endpoint: String
    let transport: String
}

struct VPNCollection: Codable, Equatable {
    var profiles: [VPNProfile] = []
    var selected: UUID?
    var active: VPNProfile? { profiles.first { $0.id == selected } }
}

struct VPNSecret: Codable {
    let link: String
    let address: String

    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.pavloniym.AppCage.vpn",
         kSecAttrAccount as String: id.uuidString]
    }

    private static func check(_ status: OSStatus) throws {
        if status != errSecSuccess {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
            throw CageError("Связка ключей macOS. \(message)")
        }
    }

    func store(_ id: UUID) throws {
        let data = try JSONEncoder().encode(self)
        var query = Self.query(id)
        let changes = [kSecValueData as String: data]
        let result = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if result == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrLabel as String] = "App Cage VPN · " + id.uuidString
            try Self.check(SecItemAdd(query as CFDictionary, nil))
        } else { try Self.check(result) }
    }

    static func read(_ id: UUID) throws -> Self {
        var query = query(id)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &item))
        guard let data = item as? Data else { throw CageError("У профиля нет данных подключения.") }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func remove(_ id: UUID) throws {
        let result = SecItemDelete(query(id) as CFDictionary)
        if result != errSecItemNotFound { try check(result) }
    }
}

// Build the complete Xray configuration from accepted fields only. An imported
// link cannot supply inbound listeners, DNS servers, routes or a direct fallback.
struct VPNConnection {
    let server: String
    let port: Int
    var endpoint: String { "\(server):\(port)" }
    var needsDNS: Bool { !Self.publicIPv4(server) }
    let transport: String
    private let configuration: (String) -> [String: Any]
    let external = VZMACAddress.randomLocallyAdministered().string
    let inside = VZMACAddress.randomLocallyAdministered().string

    init(profile: VPNProfile) throws {
        try self.init(secret: VPNSecret.read(profile.id))
        guard endpoint == profile.endpoint else { throw CageError("Адрес профиля изменился. Сохраните его ещё раз.") }
    }

    init(secret: VPNSecret) throws {
        let link = secret.link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard link.utf8.count <= 8192, let url = URLComponents(string: link),
              let proto = url.scheme?.lowercased(), ["vless", "trojan"].contains(proto),
              let credential = url.user, !credential.isEmpty, url.password == nil, let host = url.host, !host.isEmpty,
              let port = url.port, (1...65535).contains(port) else {
            throw CageError("Нужна ссылка vless:// или trojan:// с адресом и портом сервера.")
        }
        let override = secret.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty {
            guard Self.publicIPv4(override) else { throw CageError("Введите публичный IPv4 без порта.") }
            server = override
        } else if Self.publicIPv4(host) {
            server = host
        } else {
            guard let domain = url.url?.host?.lowercased(), Self.validDomain(domain) else {
                throw CageError("В ссылке нужен домен или публичный IPv4 сервера. IPv6 не поддерживается.")
            }
            server = domain
        }
        self.port = port
        var values = [String: String]()
        for item in url.queryItems ?? [] {
            guard values[item.name] == nil else { throw CageError("Повторяющийся параметр ссылки VPN.") }
            values[item.name] = item.value ?? ""
        }
        let security = values["security"] ?? (proto == "trojan" ? "tls" : "")
        let method = values["type"] ?? "tcp"
        let network = method == "tcp" ? "raw" : method
        guard ["tls", "reality"].contains(security), ["raw", "ws", "grpc"].contains(network),
              !(security == "reality" && network == "ws"),
              ["", "none"].contains(values["headerType"] ?? ""), ["", "none"].contains(values["encryption"] ?? ""),
              !["1", "true"].contains(values["allowInsecure"] ?? "") else {
            throw CageError("Поддерживаются TCP, WebSocket и gRPC с TLS, а также TCP и gRPC с REALITY. Отключать проверку сертификата нельзя.")
        }
        let sni = values["sni"] ?? values["serverName"] ?? host
        guard !sni.isEmpty else { throw CageError("Укажите SNI сервера.") }
        var stream: [String: Any] = ["network": network, "security": security]
        var tls: [String: Any] = ["serverName": sni]
        if let fp = values["fp"], !fp.isEmpty {
            guard !["unsafe", "hellogolang"].contains(fp.lowercased()) else { throw CageError("Недопустимый параметр TLS.") }
            tls["fingerprint"] = fp
        }
        if security == "reality" {
            let sid = values["sid"] ?? ""
            guard let key = values["pbk"], !key.isEmpty, sid.count <= 16, sid.count.isMultiple(of: 2),
                  sid.allSatisfy(\.isHexDigit) else { throw CageError("Проверьте параметры pbk и sid профиля REALITY.") }
            tls["password"] = key
            tls["shortId"] = sid
            if tls["fingerprint"] == nil { tls["fingerprint"] = "chrome" }
            if let path = values["spx"] { tls["spiderX"] = path }
            if let verify = values["pqv"] { tls["mldsa65Verify"] = verify }
            stream["realitySettings"] = tls
        } else {
            if let alpn = values["alpn"], !alpn.isEmpty { tls["alpn"] = alpn.components(separatedBy: ",") }
            stream["tlsSettings"] = tls
        }
        if network == "ws" {
            stream["wsSettings"] = ["path": values["path"] ?? "/", "host": values["host"] ?? sni]
        } else if network == "grpc" {
            stream["grpcSettings"] = ["serviceName": values["serviceName"] ?? "", "authority": values["authority"] ?? sni,
                                      "multiMode": values["mode"] == "multi"] as [String: Any]
        }
        var settings: [String: Any] = ["port": port]
        if proto == "vless" {
            let flow = values["flow"] ?? ""
            guard ["", "xtls-rprx-vision", "xtls-rprx-vision-udp443"].contains(flow),
                  flow.isEmpty || network == "raw" else { throw CageError("Несовместимые параметры flow и type.") }
            settings["id"] = credential
            settings["encryption"] = "none"
            settings["flow"] = flow
        } else { settings["password"] = credential }
        let inbound: [String: Any] = ["listen": "192.168.238.2", "port": 10808, "protocol": "socks",
                                      "settings": ["auth": "noauth", "udp": false] as [String: Any]]
        configuration = { ip in
            var destination = settings
            destination["address"] = ip
            let outbound: [String: Any] = ["protocol": proto, "settings": destination, "streamSettings": stream]
            return ["log": ["loglevel": "none"], "inbounds": [inbound], "outbounds": [outbound]]
        }
        transport = "\(proto.uppercased()) · \(security.uppercased()) · \(method.uppercased())"
    }

    func bootstrap() throws -> Data {
        var packet: [String: Any] = ["External": external.lowercased(), "Inside": inside.lowercased(),
                                    "Epoch": Int(Date().timeIntervalSince1970)]
        if needsDNS { packet["Domain"] = server }
        else { packet["Config"] = configuration(server) }
        return try Self.encode(packet)
    }

    // Send credentials only after the temporary resolver uplink has been closed.
    func resolved(_ ip: String) throws -> (endpoint: String, packet: Data) {
        guard needsDNS, Self.publicIPv4(ip) else {
            throw CageError("Linux-шлюз не получил публичный IPv4 сервера VPN.")
        }
        return ("\(ip):\(port)", try Self.encode(["Config": configuration(ip)]))
    }

    private static func encode(_ packet: [String: Any]) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: packet)
        guard data.count < 32768 else { throw CageError("Слишком большой профиль VPN.") }
        return data + Data([10])
    }

    private static func validDomain(_ name: String) -> Bool {
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, labels.count > 1, labels.last?.contains(where: \.isLetter) == true else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    private static func publicIPv4(_ ip: String) -> Bool {
        let bytes = ip.split(separator: ".").compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == ip,
              (1..<224).contains(bytes[0]), ![10, 127].contains(bytes[0]) else { return false }
        if bytes[0] == 100 && (64...127).contains(bytes[1]) { return false }
        if bytes[0] == 169 && bytes[1] == 254 { return false }
        if bytes[0] == 172 && (16...31).contains(bytes[1]) { return false }
        if bytes[0] == 192 && bytes[1] == 168 { return false }
        if bytes[0] == 198 && [18, 19].contains(bytes[1]) { return false }
        let reserved: [[UInt8]] = [[192, 0, 0], [192, 0, 2], [192, 88, 99], [198, 51, 100], [203, 0, 113]]
        return !reserved.contains(Array(bytes.prefix(3)))
    }
}
