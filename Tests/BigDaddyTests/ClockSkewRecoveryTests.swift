import CryptoKit
import Foundation
import Network
import XCTest
@testable import BigDaddy

/// 系统时间被拨开之后，签名请求还能不能用。
///
/// 不去改这台机器的系统时间，而是让假服务端的钟偏离本机：对客户端来说是同一件事。假服务端
/// 按真后端的规矩办事——时间戳差出 300 秒，或者签名对不上，就回 401。
final class ClockSkewRecoveryTests: XCTestCase {
    private let identity = DeviceIdentity(fingerprint: "test-fingerprint", secretHash: "test-secret-hash")
    private var server: FakeDeviceServer!

    override func tearDown() {
        server.stop()
        super.tearDown()
    }

    private func makeClient(serverAheadBy skew: TimeInterval, secret: String? = nil) async throws -> BigDaddyClient {
        server = try FakeDeviceServer(skew: skew, secretHash: secret ?? identity.secretHash)
        let client = BigDaddyClient(identity: identity, baseURL: try await server.start())
        client.config.bound = true
        return client
    }

    func testSignedRequestsSurviveAWrongSystemClockInBothDirections() async throws {
        for skew: TimeInterval in [600, -600, 86_400, -86_400] {
            let client = try await makeClient(serverAheadBy: skew)

            let first = await client.verifyExitPassword("123456")
            XCTAssertEqual(first, .approved, "时钟差 \(skew) 秒")
            XCTAssertFalse(client.credentialsInvalid, "时间不对不是凭据失效")
            XCTAssertEqual(server.statuses, [401, 200], "纠正时间后只重发一次")
            XCTAssertEqual(client.trustedNow.timeIntervalSinceNow, skew, accuracy: 3)

            // 有了参照，后面的请求一次就过
            let second = await client.verifyExitPassword("123456")
            XCTAssertEqual(second, .approved)
            XCTAssertEqual(server.statuses, [401, 200, 200])
            server.stop()
        }
    }

    func testRealCredentialFailureIsNotRetried() async throws {
        let client = try await makeClient(serverAheadBy: 0, secret: "another-secret")

        let ok = await client.verifyExitPassword("123456")
        XCTAssertEqual(ok, .disconnected)
        XCTAssertTrue(client.credentialsInvalid)
        XCTAssertEqual(server.statuses, [401])
    }

    /// 凭据已知失效时截图传不上去，不截也不传。
    func testNoScreenshotWhileCredentialsAreInvalid() async throws {
        let client = try await makeClient(serverAheadBy: 0)
        client.config.screenshotEnabled = true
        client.credentialsInvalid = true

        let result = await client.captureAndSendScreenshot(reason: "scheduled")
        XCTAssertEqual(result, .uploadFailed("device credentials invalid"))
        XCTAssertEqual(server.statuses, [])
    }

    /// 失效期间每次心跳都要重新登记；只靠 10 分钟对账的话，家长点完修复要等很久。
    func testKeepsReregisteringWhileCredentialsAreInvalid() async throws {
        let client = try await makeClient(serverAheadBy: 0)
        XCTAssertFalse(client.needsConfigSync)
        client.credentialsInvalid = true
        XCTAssertTrue(client.needsConfigSync)
    }

    /// 时钟和凭据同时有问题：纠正一次时间就停，不能来回重发。
    func testWrongClockAndWrongCredentialsStopAfterOneRetry() async throws {
        let client = try await makeClient(serverAheadBy: 600, secret: "another-secret")

        let ok = await client.verifyExitPassword("123456")
        XCTAssertEqual(ok, .disconnected)
        XCTAssertTrue(client.credentialsInvalid)
        XCTAssertEqual(server.statuses, [401, 401])
    }
}

/// 只够应付这组测试的 HTTP 服务端：一条连接答一个请求。
private final class FakeDeviceServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeDeviceServer")
    private let skew: TimeInterval
    private let secretHash: String
    private var recorded: [Int] = []

    var statuses: [Int] { queue.sync { recorded } }

    init(skew: TimeInterval, secretHash: String) throws {
        self.skew = skew
        self.secretHash = secretHash
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/api/v1")!
    }

    func stop() { listener.cancel() }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else { return }
            let buffer = buffer + data
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return self.receive(on: connection, buffer: buffer)
            }
            var lines = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let requestLine = lines.removeFirst().components(separatedBy: " ")
            var headers: [String: String] = [:]
            for line in lines {
                let parts = line.split(separator: ":", maxSplits: 1)
                headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
            }
            let body = buffer[headerEnd.upperBound...]
            guard body.count >= Int(headers["content-length"] ?? "0")! else {
                return self.receive(on: connection, buffer: buffer)
            }
            self.answer(connection, method: requestLine[0], path: requestLine[1], headers: headers, body: Data(body))
        }
    }

    private func answer(_ connection: NWConnection, method: String, path: String, headers: [String: String], body: Data) {
        let now = Date().addingTimeInterval(skew)
        let timestamp = headers["x-device-timestamp"] ?? ""
        let canonical = "\(method)\n\(path)\n\(SHA256.hash(data: body).hex)\n\(timestamp)\n\(headers["x-device-nonce"] ?? "")"
        let expected = HMAC<SHA256>.authenticationCode(
            for: Data(canonical.utf8), using: SymmetricKey(data: Data(secretHash.utf8))).data.base64URLEncodedString()
        let accepted = abs(now.timeIntervalSince1970 - (Double(timestamp) ?? 0)) <= 300
            && headers["x-device-signature"] == expected
        let status = accepted ? 200 : 401
        recorded.append(status)
        let payload = #"{"code":\#(status),"message":"","data":\#(accepted)}"#
        let response = "HTTP/1.1 \(status) X\r\nDate: \(BigDaddyDateParser.httpDate.string(from: now))\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n\(payload)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
