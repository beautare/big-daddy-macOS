import XCTest
@testable import BigDaddy

final class LocalProxyRegistryTests: XCTestCase {
    private let clash = AppIdentity(signingIdentifier: "com.west2online.ClashXPro", teamIdentifier: "MEWHFZ92DY", isPlatformBinary: false)
    private let devServer = AppIdentity(signingIdentifier: "org.nodejs.node", teamIdentifier: "HX7739G8FX", isPlatformBinary: false)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testPairsAcceptWithProxyRequestInEitherOrder() {
        var registry = LocalProxyRegistry()
        XCTAssertNil(registry.noteAccepted(by: clash, proxyPort: 7890, clientPort: 50001, at: now))
        XCTAssertFalse(registry.isLocalProxy(clash))
        XCTAssertEqual(registry.noteProxyRequest(proxyPort: 7890, clientPort: 50001, at: now), clash)
        XCTAssertTrue(registry.isLocalProxy(clash))
        XCTAssertTrue(registry.isProxyPort(7890))

        var reversed = LocalProxyRegistry()
        XCTAssertNil(reversed.noteProxyRequest(proxyPort: 7890, clientPort: 50002, at: now))
        XCTAssertEqual(reversed.noteAccepted(by: clash, proxyPort: 7890, clientPort: 50002, at: now), clash)
        XCTAssertTrue(reversed.isLocalProxy(clash))
    }

    func testReportsEachProxyOnlyOnceAndIgnoresUnpairedLoopback() {
        var registry = LocalProxyRegistry()
        _ = registry.noteAccepted(by: clash, proxyPort: 7890, clientPort: 50001, at: now)
        XCTAssertEqual(registry.noteProxyRequest(proxyPort: 7890, clientPort: 50001, at: now), clash)
        _ = registry.noteAccepted(by: clash, proxyPort: 7890, clientPort: 50003, at: now)
        XCTAssertNil(registry.noteProxyRequest(proxyPort: 7890, clientPort: 50003, at: now))

        // 本机开发服务器只收到普通请求（没有代理请求和它配对），不算代理
        _ = registry.noteAccepted(by: devServer, proxyPort: 3000, clientPort: 50004, at: now)
        XCTAssertFalse(registry.isLocalProxy(devServer))
        XCTAssertFalse(registry.isProxyPort(3000))
        XCTAssertFalse(registry.isLocalProxy(nil))
    }

    func testPortTakenOverByAnotherProgramIsNoLongerAProxyPort() {
        var registry = LocalProxyRegistry()
        _ = registry.noteAccepted(by: clash, proxyPort: 7890, clientPort: 50001, at: now)
        _ = registry.noteProxyRequest(proxyPort: 7890, clientPort: 50001, at: now)
        _ = registry.noteAccepted(by: devServer, proxyPort: 7890, clientPort: 50005, at: now)
        XCTAssertFalse(registry.isProxyPort(7890))
        XCTAssertTrue(registry.isLocalProxy(clash))
    }

    func testPendingRecordsStayBounded() {
        var registry = LocalProxyRegistry()
        for port in 0..<(LocalProxyRegistry.maxPending * 3) {
            _ = registry.noteAccepted(by: devServer, proxyPort: 3000, clientPort: UInt16(40000 + port), at: now)
            _ = registry.noteProxyRequest(proxyPort: 8080, clientPort: UInt16(port), at: now)
            XCTAssertLessThanOrEqual(registry.pendingCount, LocalProxyRegistry.maxPending)
        }
        // 过期的配对记录被清掉之后，新到的一对照样能认出来
        let later = now.addingTimeInterval(LocalProxyRegistry.pairingWindow + 1)
        _ = registry.noteAccepted(by: clash, proxyPort: 7890, clientPort: 60001, at: later)
        XCTAssertEqual(registry.noteProxyRequest(proxyPort: 7890, clientPort: 60001, at: later), clash)
    }
}
