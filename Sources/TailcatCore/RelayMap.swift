import Foundation

public enum RelayMap {
    public static func normalizedURL(_ value: String?) throws -> String? {
        let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard !text.contains(where: { $0.isWhitespace }), !text.contains("\\"),
              let url = URLComponents(string: text), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil, url.url != nil,
              url.rangeOfPort == nil || (1...65535).contains(url.port ?? 0) else {
            throw ManagerError.message("请输入完整的 HTTPS 中继地图链接")
        }
        return text
    }

    @MainActor public static func connectionAddress(_ address: String, mapURL: String?, executable: URL,
                                                     runner: any CommandExecuting) async throws -> String {
        try await connectionAddress(address, mapURL: mapURL, executable: executable, runner: runner, session: mapSession)
    }

    private static let mapSession = URLSession(configuration: .ephemeral)

    @MainActor public static func connectionAddress(_ address: String, mapURL: String?, executable: URL,
                                                     runner: any CommandExecuting, session: URLSession) async throws -> String {
        guard let text = try normalizedURL(mapURL), let url = URL(string: text) else { return address }
        let parsed = try await runner.run(Command(executable, ["parse", address], timeout: 5), onOutput: { _ in })
        try Task.checkCancellation()
        guard !parsed.cancelled else { throw CancellationError() }
        guard !parsed.timedOut, parsed.exitCode == 0,
              let current = try? JSONDecoder().decode(AddressRoute.self, from: Data(parsed.output.utf8)) else {
            throw ManagerError.message("Tailcat 无法解析设备地址，请核对车机提供的连接地址")
        }

        let map = try await download(url, session: session)
        try Task.checkCancellation()
        return try replacingRoute(in: address, with: map.region(for: current))
    }

    private static func download(_ url: URL, session: URLSession) async throws -> RelayDocument {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        request.setValue("client", forHTTPHeaderField: "Tailcat-Mode")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.url?.scheme?.lowercased() == "https" else { throw URLError(.badServerResponse) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return try JSONDecoder().decode(RelayDocument.self, from: data)
        } catch {
            try Task.checkCancellation()
            throw ManagerError.message("无法读取中继地图，请检查 HTTPS 链接、网络和地图内容")
        }
    }

    private struct AddressRoute: Decodable {
        let RegionID: Int?
        let Region: [Region]?
    }

    private struct RelayDocument: Decodable {
        let Regions: [String: Region]

        func region(for current: AddressRoute) throws -> Region {
            let regions = Regions.compactMap { key, value -> (id: Int, region: Region)? in
                guard let id = Int(key), id > 0, (value.RegionID ?? id) == id,
                      !value.relayNodes.isEmpty else { return nil }
                return (id, value)
            }
            guard !regions.isEmpty else { throw ManagerError.message("中继地图中没有可用的节点") }
            if regions.count == 1 { return regions[0].region }
            if let match = regions.first(where: { $0.id == current.RegionID }) { return match.region }
            let prior = Set((current.Region ?? []).flatMap { $0.relayNodes.map(\.endpoint) })
            let matches = regions.filter { $0.region.relayNodes.contains { prior.contains($0.endpoint) } }
            guard matches.count == 1 else {
                throw ManagerError.message("地图含多个区域，无法确定车机使用的节点。请使用单一区域的地图，或更新车机的 Tailcat 地址")
            }
            return matches[0].region
        }
    }

    private struct Region: Decodable {
        let RegionID: Int?
        let Nodes: [Node]?
        var relayNodes: [Node] { (Nodes ?? []).filter { $0.STUNOnly != true && !$0.HostName.isEmpty } }
    }

    private struct Node: Decodable {
        let HostName: String
        let CertName, IPv4, IPv6: String?
        let STUNPort, DERPPort: Int?
        let STUNOnly, InsecureForTests: Bool?
        var endpoint: String {
            let port = DERPPort ?? 0
            return "\(HostName.lowercased()):\(port == 0 ? 443 : port)"
        }

        // Names mirror tailcat's wireNode. Keep the non-default ports and TLS name.
        func wireFields() throws -> [UInt8] {
            guard (0...65535).contains(DERPPort ?? 0), (-1...65535).contains(STUNPort ?? 0) else {
                throw ManagerError.message("中继地图中的端口无效")
            }
            var pairs = [(String, [UInt8])]()
            for (key, value) in [("h", HostName), ("t", CertName), ("4", IPv4), ("6", IPv6)] {
                if let value, !value.isEmpty { pairs.append((key, CBOR.text(value))) }
            }
            for (key, port) in [("s", STUNPort), ("d", DERPPort)] {
                if let port, port != 0 { pairs.append((key, port < 0 ? [0x20] : CBOR.head(0, port))) }
            }
            if InsecureForTests == true { pairs.append(("x", [0xf5])) }
            return CBOR.map(pairs)
        }
    }

    private static func replacingRoute(in address: String, with region: Region) throws -> String {
        guard Credentials.isPlausible(address) else { throw CBOR.invalid }
        var base64 = String(address.dropFirst(2)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { throw CBOR.invalid }
        let original = [UInt8](data)
        var reader = CBOR(bytes: original)
        let (major, count) = try reader.readHead()
        guard major == 5, let count, count <= original.count / 2 else { throw CBOR.invalid }
        var kept = [UInt8](), keptCount = 0
        for _ in 0..<count {
            let start = reader.index
            let key = try reader.readText()
            try reader.skip()
            if key != "i" && key != "r" { kept += original[start..<reader.index]; keptCount += 1 }
        }
        guard reader.index == original.count else { throw CBOR.invalid }

        // Tailcat's Resolve embeds up to two relay nodes. Its identity and any future
        // non-routing CBOR fields are copied byte-for-byte from the supplied address.
        let nodes = try region.relayNodes.prefix(2).map { try $0.wireFields() }
        let wireRegion = CBOR.map([("N", CBOR.head(4, nodes.count) + nodes.flatMap { $0 })])
        let wire = CBOR.head(5, keptCount + 1) + kept + CBOR.text("r") + [0x81] + wireRegion
        let result = "tc" + Data(wire).base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        guard Credentials.isPlausible(result) else { throw ManagerError.message("地图生成的 Tailcat 地址过长") }
        return result
    }
}

// Tailcat emits a definite-length CBOR map. Walk item boundaries instead of
// searching for field markers inside keys, arbitrary byte strings or nested maps.
private struct CBOR {
    let bytes: [UInt8]
    var index = 0
    static var invalid: ManagerError { .message("设备的 Tailcat 地址格式无效") }
    static func head(_ major: UInt8, _ count: Int) -> [UInt8] {
        let prefix = major << 5
        if count < 24 { return [prefix | UInt8(count)] }
        if count <= 255 { return [prefix | 24, UInt8(count)] }
        if count <= 65535 { return [prefix | 25, UInt8(count >> 8), UInt8(truncatingIfNeeded: count)] }
        return [prefix | 26] + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: count >> $0) }
    }
    static func text(_ value: String) -> [UInt8] { head(3, value.utf8.count) + value.utf8 }
    static func map(_ pairs: [(String, [UInt8])]) -> [UInt8] {
        head(5, pairs.count) + pairs.flatMap { text($0.0) + $0.1 }
    }

    mutating func readHead() throws -> (UInt8, Int?) {
        guard index < bytes.count else { throw Self.invalid }
        let byte = bytes[index], info = Int(byte & 31)
        index += 1
        if info < 24 { return (byte >> 5, info) }
        guard (24...27).contains(info) else { throw Self.invalid }
        let size = 1 << (info - 24)
        guard size <= bytes.count - index else { throw Self.invalid }
        var value: UInt64 = 0
        for end in index..<index + size { value = value << 8 | UInt64(bytes[end]) }
        index += size
        return (byte >> 5, Int(exactly: value))
    }

    mutating func readText() throws -> String {
        let (major, count) = try readHead()
        guard major == 3, let count, count <= bytes.count - index else { throw Self.invalid }
        defer { index += count }
        guard let text = String(bytes: bytes[index..<index+count], encoding: .utf8) else { throw Self.invalid }
        return text
    }

    mutating func skip(depth: Int = 0) throws {
        guard depth < 64 else { throw Self.invalid }
        let (major, count) = try readHead()
        switch major {
        case 2, 3:
            guard let count, count <= bytes.count - index else { throw Self.invalid }
            index += count
        case 4, 5:
            let items = major == 5 ? 2 : 1
            guard let count, count <= (bytes.count - index) / items else { throw Self.invalid }
            for _ in 0..<count * items { try skip(depth: depth + 1) }
        case 6: try skip(depth: depth + 1)
        default: break  // Integer, simple value or float; readHead already consumed it.
        }
    }
}
