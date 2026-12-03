import CryptoKit
import Foundation
import Network

/// Explicit ADB public key offer understood by EVCC's car-side Tailcat.
///
/// Sent as the first packet on the forwarded ADB port. EVCC's Tailcat answers it
/// itself (it never reaches adbd) and EVCC asks the person at the car to confirm
/// the key. Works for plain TCP ADB and wireless-debugging (TLS) ports alike.
/// Protocol: EVCC-App docs/development/tailcat-adb-key-assist.md.
public enum ADBKeyOffer {
    public static let command: UInt32 = 0x594b5645 // "EVKY"
    public static let version: UInt32 = 1
    static let headerSize = 24
    static let maxPayload = 4096

    public enum Status: Equatable {
        case queued, invalidKey, busy, unavailable, unknown(UInt32)

        init(code: UInt32) {
            switch code {
            case 0: self = .queued
            case 1: self = .invalidKey
            case 2: self = .busy
            case 3: self = .unavailable
            default: self = .unknown(code)
            }
        }

        public var message: String {
            switch self {
            case .queued: return "已发送，请车机端在 EVCC 弹窗中核对指纹并允许，然后重新连接"
            case .invalidKey: return "车机拒绝了公钥：格式无效"
            case .busy: return "车机待确认的请求过多，请稍后重试"
            case .unavailable: return "车机暂时无法记录公钥请求，请检查 EVCC 运行服务"
            case .unknown(let code): return "车机返回未知状态 \(code)"
            }
        }
    }

    public struct Reply: Equatable {
        public let status: Status
        public let fingerprint: String
        public init(status: Status, fingerprint: String) { self.status = status; self.fingerprint = fingerprint }
    }

    public enum OfferError: LocalizedError, Equatable {
        case noKey(String), notSupported, malformedReply, connection(String)
        public var errorDescription: String? {
            switch self {
            case .noKey(let detail): return "未找到本机 ADB 公钥：\(detail)"
            case .notSupported: return "车机端 Tailcat 不支持发送公钥（需要运行组件 0.8.0-evcc.1 及以上，可在车机 EVCC 的 Tailcat 卡片点“检查更新”），或改为在车机 EVCC 的 Tailcat 设置中粘贴公钥"
            case .malformedReply: return "车机返回了无法识别的响应"
            case .connection(let detail): return "无法连接本地 ADB 入口：\(detail)"
            }
        }
    }

    /// The base64 key token of an adbkey.pub line, without its comment.
    public static func keyToken(_ text: String) -> String? {
        let token = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }).first.map(String.init) ?? ""
        guard let raw = Data(base64Encoded: token), raw.count == 524,
              raw.prefix(4).elementsEqual([64, 0, 0, 0]) else { return nil }
        return token
    }

    /// Same format as Android's USB debugging dialog: MD5 of the decoded key.
    public static func fingerprint(_ token: String) -> String? {
        guard let raw = Data(base64Encoded: token) else { return nil }
        return Insecure.MD5.hash(data: raw).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    public static func packet(keyToken: String) -> Data {
        let payload = Data(keyToken.utf8)
        var data = Data()
        func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        put(command); put(version); put(0); put(UInt32(payload.count))
        put(payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }); put(command ^ 0xffff_ffff)
        data.append(payload)
        return data
    }

    /// Parses a complete reply; nil when more bytes are needed.
    public static func parseReply(_ data: Data) throws -> Reply? {
        guard data.count >= headerSize else { return nil }
        let bytes = [UInt8](data)
        func word(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        guard word(0) == command, word(20) == command ^ 0xffff_ffff else {
            // Anything else (an adbd reply, or nothing useful) means an older Tailcat forwarded us to adbd.
            throw OfferError.notSupported
        }
        let length = Int(word(12))
        guard length <= 64 else { throw OfferError.malformedReply }
        guard data.count >= headerSize + length else { return nil }
        let fingerprint = String(decoding: bytes[headerSize..<(headerSize + length)], as: UTF8.self)
        return Reply(status: Status(code: word(8)), fingerprint: fingerprint)
    }

    /// Sends the offer to a local forwarded ADB entry such as 127.0.0.1:5556.
    public static func send(host: String, port: UInt16, keyToken: String, timeout: TimeInterval = 8) async throws -> Reply {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw OfferError.connection("端口无效") }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "tailcat.adb-key-offer")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Reply, Error>) in
                let lock = NSLock()
                var finished = false
                var received = Data()
                func finish(_ result: Result<Reply, Error>) {
                    lock.lock(); defer { lock.unlock() }
                    guard !finished else { return }
                    finished = true
                    connection.cancel()
                    continuation.resume(with: result)
                }
                func receive() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 512) { data, _, isComplete, error in
                        if let data { received.append(data) }
                        do {
                            if let reply = try parseReply(received) { return finish(.success(reply)) }
                        } catch { return finish(.failure(error)) }
                        if let error { return finish(.failure(OfferError.connection(error.localizedDescription))) }
                        // adbd closes or ignores an unknown first packet: an old Tailcat forwarded it.
                        if isComplete { return finish(.failure(OfferError.notSupported)) }
                        receive()
                    }
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: packet(keyToken: keyToken), completion: .contentProcessed { error in
                            if let error { finish(.failure(OfferError.connection(error.localizedDescription))) }
                        })
                        receive()
                    case .failed(let error):
                        finish(.failure(OfferError.connection(error.localizedDescription)))
                    default: break
                    }
                }
                queue.asyncAfter(deadline: .now() + timeout) { finish(.failure(OfferError.notSupported)) }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Reads ~/.android/adbkey.pub (or $ANDROID_USER_HOME/adbkey.pub).
    public static func defaultPublicKeyURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let base = environment["ANDROID_USER_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".android")
        return base.appendingPathComponent("adbkey.pub")
    }
}
