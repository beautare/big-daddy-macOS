import Foundation

/// 认出本机上的代理软件（Clash、Surge 一类翻墙软件，或别的本机代理）。
///
/// **按行为认，不按名字。** 一个程序 accept 的本机回环连接里，收到了别的程序发来的代理请求
/// （ProxyRequestTarget 认得出的 CONNECT / SOCKS），它就是本机代理。改名、自己编译的客户端
/// 照样认得出，也不需要维护一份翻墙软件清单。
///
/// 一条回环 TCP 连接在过滤器里是两条流，各自到达、先后不定：
/// - 发起方的出站流：本地端口 = 临时端口 E，远端端口 = 代理端口 P，代理请求在它的出站数据里；
/// - 代理那一侧 accept 出来的入站流：本地端口 P，远端端口 E，它的发起程序就是代理。
/// 所以按 (E, P) 配对：哪边先到就先记下，另一边到了再对上。
///
/// 值类型、不加锁，由 FilterDataProvider 在 policyLock 下使用。认出来的结果只活在扩展进程里，
/// 扩展重启后清零，孩子再用一次代理就会重新认出。
struct LocalProxyRegistry {
    private struct PortPair: Hashable {
        let client: UInt16
        let proxy: UInt16
    }

    /// 等另一边到来的最长时间。两条流在同一次握手里出现，正常情况下相差不到一秒。
    static let pairingWindow: TimeInterval = 30
    /// 等配对的记录最多留这么多条：本机程序之间的回环连接都会经过这里，绝大多数永远等不到配对。
    static let maxPending = 512

    private var accepted: [PortPair: (identity: AppIdentity, at: Date)] = [:]
    private var requested: [PortPair: Date] = [:]
    /// 代理端口 → 在这个端口上收过代理请求的程序
    private var proxyPorts: [UInt16: AppIdentity] = [:]
    private(set) var proxies: Set<AppIdentity> = []

    /// 还在等另一边配对的记录数，不超过 maxPending。
    var pendingCount: Int { accepted.count + requested.count }

    /// 入站回环流：identity accept 了一条从 clientPort 连到 proxyPort 的连接。
    /// 返回值是这次**新**认出的代理。
    mutating func noteAccepted(by identity: AppIdentity, proxyPort: UInt16, clientPort: UInt16, at now: Date) -> AppIdentity? {
        let pair = PortPair(client: clientPort, proxy: proxyPort)
        if requested.removeValue(forKey: pair) != nil {
            return mark(identity, port: proxyPort)
        }
        // 端口换了主人：代理退出后别的程序监听了同一个端口，它不再是代理端口
        if let owner = proxyPorts[proxyPort], owner != identity {
            proxyPorts[proxyPort] = nil
        }
        prune(now)
        accepted[pair] = (identity, now)
        return nil
    }

    /// 出站回环流里读出了代理请求。返回值是这次**新**认出的代理。
    mutating func noteProxyRequest(proxyPort: UInt16, clientPort: UInt16, at now: Date) -> AppIdentity? {
        let pair = PortPair(client: clientPort, proxy: proxyPort)
        if let accept = accepted.removeValue(forKey: pair) {
            return mark(accept.identity, port: proxyPort)
        }
        prune(now)
        requested[pair] = now
        return nil
    }

    func isLocalProxy(_ identity: AppIdentity?) -> Bool {
        identity.map(proxies.contains) ?? false
    }

    /// 这个端口上收过代理请求。发到这里、却读不出目的地的连接，去向我们看不到。
    func isProxyPort(_ port: UInt16) -> Bool {
        proxyPorts[port] != nil
    }

    private mutating func mark(_ identity: AppIdentity, port: UInt16) -> AppIdentity? {
        proxyPorts[port] = identity
        return proxies.insert(identity).inserted ? identity : nil
    }

    private mutating func prune(_ now: Date) {
        guard accepted.count + requested.count >= Self.maxPending else { return }
        accepted = accepted.filter { now.timeIntervalSince($0.value.at) < Self.pairingWindow }
        requested = requested.filter { now.timeIntervalSince($0.value) < Self.pairingWindow }
        if accepted.count + requested.count >= Self.maxPending {
            accepted.removeAll()
            requested.removeAll()
        }
    }
}

/// 浏览器发给本机代理（Clash、Surge 一类翻墙软件的系统代理端口）的第一段请求里写着的
/// 真正目的地。
///
/// 系统代理模式下浏览器的 socket 连的是 127.0.0.1:端口，翻墙软件再替它连出去：走节点的那
/// 一段是加密的，认不出网址；只有浏览器→本机代理这一段里，目的地还是明文。所以要管住
/// 翻墙之后的网站访问，只能在这一段上认。三种代理协议都是客户端先开口、目的地写在最前面：
///
/// - HTTP CONNECT：`CONNECT host:port HTTP/1.1`，HTTPS 网站走这条，之后才在隧道里发 ClientHello；
/// - HTTP 转发：`GET http://host/path HTTP/1.1`，明文 http 网址走这条；
/// - SOCKS5 / SOCKS4(a)：二进制请求里带域名或地址。SOCKS5 的问候和请求之间隔着代理的一次
///   回复，所以要等第二段数据到了才认得出。
///
/// 与 HandshakeHostname 的区别：本机上大量程序之间也用 TCP 回环通信（开发服务器、数据库、
/// 各种辅助进程），它们发的普通请求（`GET / HTTP/1.1` + `Host: localhost`）**不是**代理请求，
/// 绝不能当成访问 localhost 去判白名单。所以这里只认代理请求特有的形式，其余一律 notProxy。
enum ProxyRequestTarget {
    enum Kind: String {
        case httpConnect = "CONNECT"
        case httpForward = "HTTP"
        case socks5 = "SOCKS5"
        case socks4 = "SOCKS4"
    }

    enum Result: Equatable {
        case target(host: String, kind: Kind)
        case needMoreData
        case notProxy
    }

    /// 请求行再长也该在这么多字节内结束；超过还没结束就不是代理请求。
    private static let maxRequestLineBytes = 4096

    static func parse(_ data: Data) -> Result {
        let bytes = [UInt8](data.prefix(maxRequestLineBytes))
        switch bytes.first {
        case nil: return .needMoreData
        case 0x05: return socks5(bytes)
        case 0x04: return socks4(bytes)
        default: return http(bytes)
        }
    }

    /// 目的地只写了 IP 的隧道请求（本地解析域名的 SOCKS5、SOCKS4、CONNECT IP:端口）：要访问的网址
    /// 不在请求里，而在之后隧道里的 TLS / HTTP 握手里。绝对 URI 的 HTTP 请求本身就是要发的内容，
    /// 后面没有隧道，不算。
    static func needsTunnelHostname(host: String, kind: Kind) -> Bool {
        guard kind != .httpForward else { return false }
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }

    private static func http(_ bytes: [UInt8]) -> Result {
        guard let lineEnd = bytes.firstIndex(of: 0x0d) else {
            // 请求行还没收全。开头像 HTTP 方法（大写字母）才值得再等，否则不是 HTTP。
            let looksLikeMethod = bytes.prefix(8).allSatisfy { (0x41...0x5a).contains($0) || $0 == 0x20 }
            return looksLikeMethod && bytes.count < maxRequestLineBytes ? .needMoreData : .notProxy
        }
        let parts = String(decoding: bytes[..<lineEnd], as: UTF8.self).split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/") else { return .notProxy }
        if parts[0] == "CONNECT" {
            return host(ofAuthority: parts[1]).map { .target(host: $0, kind: .httpConnect) } ?? .notProxy
        }
        // 只有发给代理的请求才用绝对形式的网址；发给普通服务器的是 `/path`
        guard parts[1].lowercased().hasPrefix("http://"),
              let host = URL(string: String(parts[1]))?.host, !host.isEmpty else { return .notProxy }
        return .target(host: host, kind: .httpForward)
    }

    private static func host(ofAuthority authority: Substring) -> String? {
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            let host = authority[authority.index(after: authority.startIndex)..<close]
            return host.isEmpty ? nil : String(host)
        }
        let host = authority.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        return host.isEmpty ? nil : host
    }

    /// `05 NMETHODS METHODS…` 问候，代理回复选定的认证方式后，客户端再发
    /// `05 CMD 00 ATYP ADDR PORT`。选了用户名密码认证时，两者之间还夹着
    /// `01 ULEN UNAME PLEN PASSWD`。只认 CONNECT（01）：UDP ASSOCIATE 的目的地在之后的
    /// UDP 包里，不在这条 TCP 连接上。
    private static func socks5(_ bytes: [UInt8]) -> Result {
        guard bytes.count >= 2 else { return .needMoreData }
        let methods = Int(bytes[1])
        guard methods > 0 else { return .notProxy }
        var index = 2 + methods
        guard bytes.count >= index else { return .needMoreData }
        if bytes.count > index, bytes[index] == 0x01 {
            guard bytes.count > index + 1 else { return .needMoreData }
            let userEnd = index + 2 + Int(bytes[index + 1])
            guard bytes.count > userEnd else { return .needMoreData }
            index = userEnd + 1 + Int(bytes[userEnd])
        }
        guard bytes.count >= index + 5 else { return .needMoreData }
        guard bytes[index] == 0x05, bytes[index + 1] == 0x01, bytes[index + 2] == 0x00 else { return .notProxy }
        let address = index + 4
        switch bytes[index + 3] {
        case 0x01:
            guard bytes.count >= address + 4 else { return .needMoreData }
            return .target(host: bytes[address..<(address + 4)].map(String.init).joined(separator: "."), kind: .socks5)
        case 0x03:
            let length = Int(bytes[address])
            guard length > 0 else { return .notProxy }
            guard bytes.count >= address + 1 + length else { return .needMoreData }
            return .target(host: String(decoding: bytes[(address + 1)...(address + length)], as: UTF8.self), kind: .socks5)
        case 0x04:
            guard bytes.count >= address + 16 else { return .needMoreData }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let raw = Array(bytes[address..<(address + 16)])
            guard inet_ntop(AF_INET6, raw, &text, socklen_t(text.count)) != nil else { return .notProxy }
            return .target(host: String(cString: text), kind: .socks5)
        default:
            return .notProxy
        }
    }

    /// `04 01 PORT(2) IP(4) USERID 00`；SOCKS4a 把 IP 写成 0.0.0.x，再在后面跟 `域名 00`。
    private static func socks4(_ bytes: [UInt8]) -> Result {
        guard bytes.count >= 9 else { return .needMoreData }
        guard bytes[1] == 0x01 else { return .notProxy }
        guard let userEnd = bytes[8...].firstIndex(of: 0) else { return .needMoreData }
        let ip = Array(bytes[4..<8])
        guard ip[0] == 0, ip[1] == 0, ip[2] == 0, ip[3] != 0 else {
            return .target(host: ip.map(String.init).joined(separator: "."), kind: .socks4)
        }
        guard userEnd + 1 < bytes.count, let nameEnd = bytes[(userEnd + 1)...].firstIndex(of: 0) else {
            return .needMoreData
        }
        guard nameEnd > userEnd + 1 else { return .notProxy }
        return .target(host: String(decoding: bytes[(userEnd + 1)..<nameEnd], as: UTF8.self), kind: .socks4)
    }
}
