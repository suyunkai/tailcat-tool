import Foundation
import Network
import TailcatCore

struct ADBKeyOfferTests {
    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private func bytes(_ hex: String) -> Data {
        var data = Data(); var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!); index = next
        }
        return data
    }

    /// Vectors produced by EVCC's car-side Tailcat (encodeADBPacket).
    func testPacketAndReplyMatchCarSideEncoding() throws {
        try expectEqual(hex(ADBKeyOffer.packet(keyToken: "QUJD")), "45564b5901000000000000000400000034010000baa9b4a651554a44")
        let reply = try ADBKeyOffer.parseReply(bytes("45564b5901000000020000000500000044010000baa9b4a641423a4344"))
        try expectEqual(reply, ADBKeyOffer.Reply(status: .busy, fingerprint: "AB:CD"))
        try expectNil(try ADBKeyOffer.parseReply(bytes("45564b59010000000000")))
        try expectThrows(try ADBKeyOffer.parseReply(Data(repeating: 0x41, count: 24)))
    }

    func testKeyTokenValidationAndFingerprint() throws {
        var raw = Data([64, 0, 0, 0]); raw.append(Data(repeating: 7, count: 520))
        let token = raw.base64EncodedString()
        try expectEqual(ADBKeyOffer.keyToken("\(token) dev@mac\n"), token)
        try expectNil(ADBKeyOffer.keyToken("QUJD user@host"))
        try expectEqual(ADBKeyOffer.fingerprint(token)?.count, 47)
    }

    /// A fake EVCC Tailcat answers; a fake old Tailcat (plain adbd) closes the connection.
    func testSendHandlesSupportedAndLegacyPeers() async throws {
        for supported in [true, false] {
            let listener = try NWListener(using: .tcp, on: .any)
            let queue = DispatchQueue(label: "fake-tailcat")
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 24, maximumLength: 4096) { _, _, _, _ in
                    if supported {
                        let reply = Data([0x45, 0x56, 0x4b, 0x59, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0,
                                          0x83, 0, 0, 0, 0xba, 0xa9, 0xb4, 0xa6, 0x41, 0x42])
                        connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
                    } else {
                        connection.cancel()
                    }
                }
            }
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.start(queue: queue)
            _ = ready.wait(timeout: .now() + 5)
            defer { listener.cancel() }
            let port = listener.port!.rawValue
            do {
                let reply = try await ADBKeyOffer.send(host: "127.0.0.1", port: port, keyToken: "QUJD", timeout: 3)
                try expectTrue(supported)
                try expectEqual(reply, ADBKeyOffer.Reply(status: .queued, fingerprint: "AB"))
            } catch let error as ADBKeyOffer.OfferError {
                try expectFalse(supported)
                try expectEqual(error, .notSupported)
            }
        }
    }
}
