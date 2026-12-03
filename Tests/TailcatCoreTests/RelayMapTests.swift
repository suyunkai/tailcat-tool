import Foundation
import TailcatCore

private final class MapFixture: URLProtocol {
    static var document = ""
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, request.value(forHTTPHeaderField: "Tailcat-Mode") == "client",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.document.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor private final class AddressParserFixture: CommandExecuting {
    var addressJSON = ""
    func start(_ command: Command, onOutput: @escaping (String) -> Void,
               onExit: @escaping (Int32) -> Void) throws -> any RunningProcess {
        throw ManagerError.message("解析中继不应启动连接")
    }
    func run(_ command: Command, onOutput: @escaping (String) -> Void) async throws -> CommandResult {
        try expectEqual(command.arguments.first, "parse")
        return CommandResult(output: addressJSON)
    }
}

@MainActor final class RelayMapTests {
    func testRouteSwitching() async throws {
        try expectNil(try RelayMap.normalizedURL("  "))
        for invalid in ["http://example.org/map", "https://example.org/map#token", "https://me:p@example.org/",
                        "https://", "https://example.org/a b", "https://example.org:65536/"] {
            try expectThrows(try RelayMap.normalizedURL(invalid))
        }
        let link = "https://fixture.invalid/map.json"
        try expectEqual(try RelayMap.normalizedURL(" \(link)\n"), link)
        let net = URLSessionConfiguration.ephemeral
        net.protocolClasses = [MapFixture.self]
        let session = URLSession(configuration: net), parser = AddressParserFixture()
        defer { session.invalidateAndCancel() }
        func routed(_ address: String, map: String? = link) async throws -> String {
            try await RelayMap.connectionAddress(address, mapURL: map, executable: URL(fileURLWithPath: "/mock/tailcat"),
                                                 runner: parser, session: session)
        }
        func encode(_ bytes: [UInt8]) -> String {
            "tc" + Data(bytes).base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        }
        // Synthetic node, discovery, and pre-shared keys. The nested future field
        // contains the literal bytes for a route key, and must survive unchanged.
        let identity = ["p", "k", "q"].enumerated().flatMap { (index, key) -> [UInt8] in
            [0x61] + key.utf8 + [0x58, 0x20] + Array(repeating: UInt8(index + 1), count: 32)
        } + [0x61, 0x7a, 0x81, 0x42, 0x61, 0x69]
        let short = encode([0xa5] + identity + [0x61, 0x69, 0x19, 0x01, 0x2e]) // region 302
        let oldName = "one.example"
        let oldEmbedded = encode([0xa5] + identity + [0x61,0x72,0x81,0xa1,0x61,0x4e,0x81,0xa1,0x61,0x68,0x6b] + Array(oldName.utf8))
        let fresh = "new.example"
        // Two non-default ports encoded in their CBOR wire fields s and d.
        let newNode = [UInt8]([0xa3,0x61,0x68,0x6b]) + Array(fresh.utf8) + [0x61,0x73,0x19,0xd9,0xcc,0x61,0x64,0x19,0x5c,0x3c]
        let expected = encode([0xa5] + identity + [0x61,0x72,0x81,0xa1,0x61,0x4e,0x81] + newNode)
        let nodes = #"{"RegionID":901,"Nodes":[{"HostName":"stun.example","STUNOnly":true},{"HostName":"new.example","DERPPort":23612,"STUNPort":55756}]}"#
        MapFixture.document = #"{"Regions":{"901":"# + nodes + "}}"
        parser.addressJSON = #"{"RegionID":302}"#
        try expectEqual(try await routed(short), expected)
        try expectEqual(try await routed(short, map: nil), short)
        parser.addressJSON = #"{"Region":[{"Nodes":[{"HostName":"one.example"}]}]}"#
        try expectEqual(try await routed(oldEmbedded), expected)

        MapFixture.document = #"{"Regions":{"901":"# + nodes + #","302":{"RegionID":302,"Nodes":[{"HostName":"one.example"}]}}}"#
        try expectEqual(try await routed(oldEmbedded), oldEmbedded)
        parser.addressJSON = #"{"RegionID":302}"#
        try expectEqual(try await routed(short), oldEmbedded)
        parser.addressJSON = #"{"RegionID":45}"#
        do {
            _ = try await routed(short)
            throw ManagerError.message("应提示多区域选择")
        } catch {
            try expectTrue(error.localizedDescription.contains("单一区域"))
            try expectFalse(error.localizedDescription.contains(short))
        }
        MapFixture.document = #"{"Regions":{"901":"# + nodes + "}}"
        if CommandLine.arguments.contains("--native-tailcat") {
            guard let path = ToolLocator.find("tailcat") else { throw ManagerError.message("Native check requires installed Tailcat") }
            let exe = URL(fileURLWithPath: path), native = ProcessRunner()
            for original in [short, oldEmbedded] {
                let result = try await RelayMap.connectionAddress(original, mapURL: link, executable: exe, runner: native, session: session)
                try expectEqual(result, expected)
                let parsed = try await native.run(Command(exe, ["parse", result]))
                try expectEqual(parsed.exitCode, 0)
                let obj = try JSONSerialization.jsonObject(with: Data(parsed.output.utf8)) as? [String: Any]
                let region = (obj?["Region"] as? [[String: Any]])?.first
                let node = (region?["Nodes"] as? [[String: Any]])?.first
                try expectEqual(node?["DERPPort"] as? Int, 23612)
                try expectEqual(node?["STUNPort"] as? Int, 55756)
                try expectEqual(node?["HostName"] as? String, fresh)
            }
        }
        let malformed = encode([0xa2, 0x61, 0x70, 0x59, 0xff, 0xff] + Array(repeating: 0, count: 20))
        do {
            _ = try await routed(malformed)
            throw ManagerError.message("应拒绝越界 CBOR")
        } catch { try expectTrue(error.localizedDescription.contains("地址格式无效")) }
    }
}
