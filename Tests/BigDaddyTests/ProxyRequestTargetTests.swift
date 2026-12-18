import XCTest
@testable import BigDaddy

/// 浏览器发给本机代理的请求里读出目的地。两个方向都要测：认错了会把翻墙流量放过去；
/// 把本机程序之间的普通回环通信误认成代理请求，又会按白名单掐断开发服务器、数据库这类连接。
final class ProxyRequestTargetTests: XCTestCase {

    private func parse(_ text: String) -> ProxyRequestTarget.Result {
        ProxyRequestTarget.parse(Data(text.utf8))
    }

    private func parse(_ bytes: [UInt8]) -> ProxyRequestTarget.Result {
        ProxyRequestTarget.parse(Data(bytes))
    }

    // MARK: - HTTP

    func testReadsConnectTarget() {
        XCTAssertEqual(
            parse("CONNECT www.facebook.com:443 HTTP/1.1\r\nHost: www.facebook.com:443\r\n\r\n"),
            .target(host: "www.facebook.com", kind: .httpConnect)
        )
        XCTAssertEqual(
            parse("CONNECT [2001:db8::1]:443 HTTP/1.1\r\n\r\n"),
            .target(host: "2001:db8::1", kind: .httpConnect)
        )
    }

    func testReadsAbsoluteFormTarget() {
        XCTAssertEqual(
            parse("GET http://example.com:8080/a?b=1 HTTP/1.1\r\nHost: example.com\r\n\r\n"),
            .target(host: "example.com", kind: .httpForward)
        )
    }

    func testOrdinaryLocalRequestIsNotProxy() {
        // 本机开发服务器收到的就是这种请求，绝不能当成访问 localhost
        XCTAssertEqual(parse("GET / HTTP/1.1\r\nHost: localhost:3000\r\n\r\n"), .notProxy)
        XCTAssertEqual(parse("POST /api HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"), .notProxy)
    }

    func testWaitsForIncompleteRequestLine() {
        XCTAssertEqual(parse("CONNECT www.face"), .needMoreData)
        XCTAssertEqual(parse("CONN"), .needMoreData)
    }

    func testBinaryAndTLSAreNotProxy() {
        XCTAssertEqual(parse([0x16, 0x03, 0x01, 0x02, 0x00, 0x01]), .notProxy)
        XCTAssertEqual(parse([0x00, 0x00, 0x00, 0x2a, 0x85, 0xa6]), .notProxy)
    }

    // MARK: - SOCKS5

    private let greeting: [UInt8] = [0x05, 0x01, 0x00]

    func testSocks5WaitsForRequestAfterGreeting() {
        XCTAssertEqual(parse(greeting), .needMoreData)
    }

    func testSocks5DomainTarget() {
        let host = Array("www.facebook.com".utf8)
        let request: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(host.count)] + host + [0x01, 0xbb]
        XCTAssertEqual(parse(greeting + request), .target(host: "www.facebook.com", kind: .socks5))
    }

    func testSocks5AddressTargets() {
        XCTAssertEqual(
            parse(greeting + [0x05, 0x01, 0x00, 0x01, 157, 240, 1, 35, 0x01, 0xbb]),
            .target(host: "157.240.1.35", kind: .socks5)
        )
        let v6: [UInt8] = [0x20, 0x01, 0x0d, 0xb8] + Array(repeating: 0, count: 11) + [0x01]
        XCTAssertEqual(
            parse(greeting + [0x05, 0x01, 0x00, 0x04] + v6 + [0x01, 0xbb]),
            .target(host: "2001:db8::1", kind: .socks5)
        )
    }

    func testSocks5SkipsUsernamePasswordAuth() {
        let auth: [UInt8] = [0x01, 0x02] + Array("me".utf8) + [0x02] + Array("pw".utf8)
        let host = Array("x.com".utf8)
        let request: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(host.count)] + host + [0x00, 0x50]
        XCTAssertEqual(parse([0x05, 0x01, 0x02] + auth + request), .target(host: "x.com", kind: .socks5))
    }

    func testSocks5UdpAssociateIsNotProxyTarget() {
        XCTAssertEqual(parse(greeting + [0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0]), .notProxy)
    }

    // MARK: - SOCKS4

    func testSocks4AndSocks4a() {
        XCTAssertEqual(
            parse([0x04, 0x01, 0x01, 0xbb, 157, 240, 1, 35, 0x00]),
            .target(host: "157.240.1.35", kind: .socks4)
        )
        XCTAssertEqual(
            parse([0x04, 0x01, 0x01, 0xbb, 0, 0, 0, 1, 0x00] + Array("x.com".utf8) + [0x00]),
            .target(host: "x.com", kind: .socks4)
        )
        XCTAssertEqual(parse([0x04, 0x01, 0x01, 0xbb, 0, 0, 0, 1, 0x00] + Array("x.c".utf8)), .needMoreData)
    }

    // MARK: - 只写了 IP 的目的地

    /// 本地解析域名的 SOCKS5、SOCKS4、CONNECT IP：网址只能从之后隧道里的握手包读，光凭 IP 判，
    /// 黑名单会放过被禁网站、白名单会误拦名单里的网站
    func testOnlyTunnelsToBareAddressesNeedTheTunnelHostname() {
        XCTAssertTrue(ProxyRequestTarget.needsTunnelHostname(host: "157.240.1.35", kind: .socks5))
        XCTAssertTrue(ProxyRequestTarget.needsTunnelHostname(host: "2001:db8::1", kind: .socks5))
        XCTAssertTrue(ProxyRequestTarget.needsTunnelHostname(host: "157.240.1.35", kind: .socks4))
        XCTAssertTrue(ProxyRequestTarget.needsTunnelHostname(host: "2001:db8::1", kind: .httpConnect))
        XCTAssertFalse(ProxyRequestTarget.needsTunnelHostname(host: "www.facebook.com", kind: .socks5))
        XCTAssertFalse(ProxyRequestTarget.needsTunnelHostname(host: "www.facebook.com", kind: .httpConnect))
        // 绝对 URI 的请求本身就是要发的内容，后面没有隧道
        XCTAssertFalse(ProxyRequestTarget.needsTunnelHostname(host: "157.240.1.35", kind: .httpForward))
    }
}
