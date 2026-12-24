import AppKit
import ApplicationServices
// 系统音频输出状态（kAudioDevicePropertyDeviceIsRunningSomewhere）与显示休眠抑制断言
// （IOPMCopyAssertionsStatus）：两个零成本的纯元数据信号，交给服务端的 AI 研判做交叉
// 判断。"有人在出声"和"有进程在阻止息屏"合起来几乎就是"正在播放什么"的定义。
import AudioToolbox
import CoreAudio
import CryptoKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import Network
import ScreenCaptureKit
import Security
import ServiceManagement

enum EventType: String, Codable {
    case start = "START"
    case heartbeat = "HEARTBEAT"
    case idle = "IDLE"
    case resume = "RESUME"
    case shutdown = "SHUTDOWN"
    case systemShutdown = "SYSTEM_SHUTDOWN"
    case forceKill = "FORCE_KILL"
    case configUpdated = "CONFIG_UPDATED"
    case commandAck = "COMMAND_ACK"
    case appSwitch = "APP_SWITCH"
    /// 系统即将休眠（合盖、菜单里选睡眠、电源策略自动睡）。在 NSWorkspace.willSleep 的
    /// 同步窗口里抢发——不发这一条的话，"孩子合上了 MacBook"在家长端与"断网了""关机了"
    /// "客户端被强杀了"完全同形，而这几种情况该做的事完全不同。
    case sleep = "SLEEP"
    /// 系统已唤醒。除了补上时间线，它还是"结束睡眠状态"的唯一信号。
    case wake = "WAKE"
    /// 锁屏（机器仍在运行）。与 IDLE 的区别是它由系统事件确定，不靠"多久没输入"推断。
    case screenLock = "SCREEN_LOCK"
    case screenUnlock = "SCREEN_UNLOCK"
}

struct DeviceIdentity {
    let fingerprint: String
    let secretHash: String
}

enum ConfigRefreshResult: Equatable {
    case successChanged
    case successUnchanged
    case failed

    var succeeded: Bool {
        self != .failed
    }

    var changed: Bool {
        self == .successChanged
    }
}

/// 时间约定：家长在家长中心给孩子设定的一段可用时长，权威状态随 ConfigResponse.timeSession
/// 下发（nil = 当前没有进行中的约定）。只做墙钟模式——remainingSeconds 是**服务端在响应
/// 那一刻**算出的剩余秒数，客户端把它加到本机单调时钟（ProcessInfo.systemUptime）上得出
/// 本地截止点，孩子改系统时间不影响倒计时。客户端不上报任何计时事件，"到点"完全由服务端
/// 判定；这里只负责按快照在本地把旗帜渲染出来。
struct TimeSession: Codable {
    let sessionId: String
    let grantedSeconds: Int
    let remainingSeconds: Int
    let note: String?
}

extension TimeSession: Equatable {
    /// 只比 sessionId：remainingSeconds 每次配置轮询都在变，若参与相等性比较，
    /// ClientConfig 的 `config != previous` 在约定进行期间会永远判定"有变化"，让
    /// pollConfigForChildVisibility 里"只在真正变化时才做的事"（rebuildMenu、发
    /// CONFIG_UPDATED 心跳等）在每一次配置拉取时都被误触发。
    static func == (lhs: TimeSession, rhs: TimeSession) -> Bool {
        lhs.sessionId == rhs.sessionId
    }
}

/// 应用版本的单一来源：正式 .app 读打包时由 CI/package.sh 写入的 CFBundleShortVersionString；
/// 裸二进制（swift run / Xcode 直接运行）没有 Info.plist，统一返回 "dev"——
/// 菜单栏和上报后端必须用同一个值，此前分别兜底成 "?" 和假版本号 "1.0.0"，造成三处版本各说各话。
enum AppVersion {
    static let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
}

/// 通知渠道配置（后端转发截图，不存储图片）
struct NotificationChannels: Codable, Equatable {
    var email: String?
    // 独立于"是否已配置"的第二道开关：地址/凭据决定渠道有没有可用目标，这两个
    // 字段决定当前要不要真的用它。缺省（nil）按已启用处理，语义与后端一致。
    var emailEnabled: Bool?
    var telegramBotToken: String?
    var telegramChatId: String?
    var telegramEnabled: Bool?
    var feishuWebhookUrl: String?
    var feishuEnabled: Bool?
    var dingtalkWebhookUrl: String?
    var dingtalkEnabled: Bool?
}

struct ClientConfig: Codable, Equatable {
    var bound: Bool = false
    var configVersion: Int = 1
    var screenshotIntervalMins: Int = 5
    /// 是否启用定时截图（默认 false，由家长在后端配置开启）
    var screenshotEnabled: Bool = false
    /// 通知渠道（用于截图转发，后端不持久化图片）
    var notificationChannels: NotificationChannels = NotificationChannels()
    var compressQuality: Double = 0.6
    var compressMaxWidth: Int = 1280
    var aiEnabled: Bool = false
    var allowScreenshotAiProcessing: Bool = false
    /// 已绑定设备恒为 true：退出验证不是持久化开关，而是家长每次都要在 Dashboard
    /// 实时生成临时验证码（见 verifyExitPassword），这里只用于 UI 展示"是否需要验证退出"。
    var hasExitPassword: Bool = false
    var heartbeatActiveSeconds: Int = 30
    var heartbeatIdleSeconds: Int = 60
    var idleThresholdSeconds: Int = 180
    var hasPendingCommand: Bool = false
    var webFilter: WebFilterConfiguration = WebFilterConfiguration()
    /// 当前活跃的时间约定（nil = 没有）。这是客户端获取会话状态的**唯一权威来源**：
    /// 冷启动、断网恢复、睡眠唤醒、同步令牌变化全部走这条路恢复。
    var timeSession: TimeSession? = nil
    /// 家长在 Dashboard 打开的"连续性模式"：崩溃 / 强制退出后由用户级 LaunchAgent
    /// KeepAlive 拉起。缺省 false；旧后端不下发此字段时保持关闭，行为与今天一致。
    var continuityMode: Bool = false
    /// continuityMode 最近一次被家长实际改变（真的翻转过，不是每次保存表单）的时间。
    /// 旧后端不下发时为 nil，refreshConfig() 退回纯 false→true 边沿判断，行为与今天一致。
    ///
    /// 刻意保留**后端下发的原始字符串**而不解析成 Date：客户端要回答的问题是"这个值
    /// 跟我上次记下的相比变了没有"，是等值判断，不是时间先后判断。而后端下发的是不带
    /// 时区的 LocalDateTime，客户端按 `.current` 时区解释——同一个字符串在夏令时切换
    /// 前后会解析出相差一小时的绝对时刻，一旦拿去做 `>` 比较，一个从没变过的时间戳会
    /// 在入冬后凭空显得"更新了"，把孩子的本地覆盖无端清掉。存原文比就没有这个问题，
    /// 也顺带不依赖后端时钟单调（NTP 回拨同样会破坏先后比较）。
    var continuityModeUpdatedAt: String? = nil
    /// 这台设备绑定到哪个家长账号，**已经由服务端脱敏**（t***@g***.com）。
    ///
    /// 完整邮箱从不下发到这里——看这块屏幕的往往是孩子，而客户端二进制是可以被逆向的。
    /// 客户端把它显示在四处：菜单栏状态行、「关于」窗口、首启的知情披露、以及退出验证码
    /// 弹窗。前三处是给孩子的透明度（数据到底去了谁那里），最后一处同时也是给家长的——
    /// “我当初用的哪个邮箱注册的”这个问题，孩子那台电脑上恰好有最可靠的答案。
    ///
    /// 未绑定 / 旧后端时为 nil，四处都不显示这一行。
    var boundToEmailMasked: String? = nil
    /// 家长与孩子短消息的摘要（模式、申请开关、revision）。旧后端不下发时为 nil，
    /// 菜单里不出现消息入口，也不去拉对话。
    var messaging: ClientMessagingSummary? = nil
    /// 这份配置对应的同步令牌。心跳每次都带回服务端当前的令牌，与这里的不同就说明
    /// 家长那边改了什么（设置、网站规则、约定、限网、消息），该重拉一次配置了。
    var syncToken: String? = nil
    /// 家长请求跳过该时刻（Epoch 毫秒）及之前常规离线补传的水位线
    var backfillDiscardBeforeEpochMillis: Int64? = nil

    init() {
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bound = try container.decodeIfPresent(Bool.self, forKey: .bound) ?? false
        configVersion = try container.decodeIfPresent(Int.self, forKey: .configVersion) ?? 1
        screenshotIntervalMins = try container.decodeIfPresent(Int.self, forKey: .screenshotIntervalMins) ?? 5
        screenshotEnabled = try container.decodeIfPresent(Bool.self, forKey: .screenshotEnabled) ?? false
        notificationChannels = try container.decodeIfPresent(NotificationChannels.self, forKey: .notificationChannels) ?? NotificationChannels()
        compressQuality = try container.decodeIfPresent(Double.self, forKey: .compressQuality) ?? 0.6
        compressMaxWidth = try container.decodeIfPresent(Int.self, forKey: .compressMaxWidth) ?? 1280
        aiEnabled = try container.decodeIfPresent(Bool.self, forKey: .aiEnabled) ?? false
        allowScreenshotAiProcessing = try container.decodeIfPresent(Bool.self, forKey: .allowScreenshotAiProcessing) ?? false
        hasExitPassword = try container.decodeIfPresent(Bool.self, forKey: .hasExitPassword) ?? false
        heartbeatActiveSeconds = try container.decodeIfPresent(Int.self, forKey: .heartbeatActiveSeconds) ?? 30
        heartbeatIdleSeconds = try container.decodeIfPresent(Int.self, forKey: .heartbeatIdleSeconds) ?? 60
        idleThresholdSeconds = try container.decodeIfPresent(Int.self, forKey: .idleThresholdSeconds) ?? 180
        hasPendingCommand = try container.decodeIfPresent(Bool.self, forKey: .hasPendingCommand) ?? false
        webFilter = try container.decodeIfPresent(WebFilterConfiguration.self, forKey: .webFilter) ?? WebFilterConfiguration()
        timeSession = try container.decodeIfPresent(TimeSession.self, forKey: .timeSession)
        continuityMode = try container.decodeIfPresent(Bool.self, forKey: .continuityMode) ?? false
        continuityModeUpdatedAt = try container.decodeIfPresent(String.self, forKey: .continuityModeUpdatedAt)
        boundToEmailMasked = try container.decodeIfPresent(String.self, forKey: .boundToEmailMasked)
        messaging = try container.decodeIfPresent(ClientMessagingSummary.self, forKey: .messaging)
        syncToken = try container.decodeIfPresent(String.self, forKey: .syncToken)
        backfillDiscardBeforeEpochMillis = try container.decodeIfPresent(Int64.self, forKey: .backfillDiscardBeforeEpochMillis)
    }
}

/// 离线补传跳过的本机回执状态持久化：
/// 1. 记住已成功向服务端回执过的最高水位线，避免重复回执；
/// 2. 暂存"本地已从磁盘摘除常规记录、但回执请求因网络抖动尚未送达"的统计快照，
///    防止下次重试时因队列已被清空而丢失 droppedCount 与 preservedEvents 摘要。
enum BackfillCancelState {
    private static let lastAckedKey = "BigDaddyLastAckedBackfillDiscardMs"
    private static let pendingAckCutoffKey = "BigDaddyPendingBackfillAckCutoffMs"
    private static let pendingAckDataKey = "BigDaddyPendingBackfillAckPayload"
    private static let stateLock = NSLock()

    static func needsHandling(_ cutoffEpochMillis: Int64?) -> Bool {
        guard let cutoff = cutoffEpochMillis, cutoff > 0 else { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        let lastAcked = (UserDefaults.standard.object(forKey: lastAckedKey) as? NSNumber)?.int64Value ?? 0
        return cutoff > lastAcked
    }

    static func pendingAckPayload(for cutoffEpochMillis: Int64) -> [String: Any]? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let savedCutoff = (UserDefaults.standard.object(forKey: pendingAckCutoffKey) as? NSNumber)?.int64Value
        guard savedCutoff == cutoffEpochMillis,
              let data = UserDefaults.standard.data(forKey: pendingAckDataKey),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    /// 已清理完、回执还没送达的那条水位线（没有则为 nil）。
    static func pendingAckCutoff() -> Int64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (UserDefaults.standard.object(forKey: pendingAckCutoffKey) as? NSNumber)?.int64Value
    }

    static func savePendingAck(cutoffEpochMillis: Int64, result: PendingQueue.DiscardResult) {
        var payload: [String: Any] = [
            "discardedBeforeEpochMillis": cutoffEpochMillis,
            "droppedCount": result.droppedCount,
            "keptSecurityCount": result.keptSecurityCount,
            "keptPowerCount": result.keptPowerCount,
            "preservedEvents": result.preservedEvents.map { $0.toPayload() }
        ]
        if let oldest = result.oldestDroppedAt {
            payload["oldestDroppedAt"] = BigDaddyDateFormatter.iso8601.string(from: oldest)
        }
        if let newest = result.newestDroppedAt {
            payload["newestDroppedAt"] = BigDaddyDateFormatter.iso8601.string(from: newest)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        stateLock.lock()
        defer { stateLock.unlock() }
        UserDefaults.standard.set(NSNumber(value: cutoffEpochMillis), forKey: pendingAckCutoffKey)
        UserDefaults.standard.set(data, forKey: pendingAckDataKey)
    }

    static func markAcked(_ cutoffEpochMillis: Int64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let current = (UserDefaults.standard.object(forKey: lastAckedKey) as? NSNumber)?.int64Value ?? 0
        if cutoffEpochMillis > current {
            UserDefaults.standard.set(NSNumber(value: cutoffEpochMillis), forKey: lastAckedKey)
        }
        let savedCutoff = (UserDefaults.standard.object(forKey: pendingAckCutoffKey) as? NSNumber)?.int64Value
        if savedCutoff == cutoffEpochMillis {
            UserDefaults.standard.removeObject(forKey: pendingAckCutoffKey)
            UserDefaults.standard.removeObject(forKey: pendingAckDataKey)
        }
    }

    static func clear() {
        stateLock.lock()
        defer { stateLock.unlock() }
        UserDefaults.standard.removeObject(forKey: lastAckedKey)
        UserDefaults.standard.removeObject(forKey: pendingAckCutoffKey)
        UserDefaults.standard.removeObject(forKey: pendingAckDataKey)
    }
}

/// 两次心跳之间的应用切换次数计数器：NSWorkspace 的切换通知在主线程回调递增，
/// sendHeartbeat 在（可能是后台的）Task 里读取并清零，用锁避免读写竞争。
final class SwitchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    /// 取走当前计数并清零，计数从这一刻起重新累积到下一次心跳
    func takeAndReset() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let value = count
        count = 0
        return value
    }
}

/// 时间约定倒计时的本地定锚点，在一次成功的 refreshConfig() 里由 remainingSeconds 折算而来。
///
/// 双锚而不是单锚：`uptimeDeadline` 用 `ProcessInfo.systemUptime`（不计睡眠时长，但不受
/// 孩子改系统时钟影响），`wallDeadline` 用墙钟 `Date()`（睡眠时间照走，但能被改钟绕过）。
/// 到点判定取两者中**更早**的那个——合盖睡眠时靠 wallDeadline 兜底（uptime 不动，wall
/// 已经过去了），孩子把系统时间往后拨时靠 uptimeDeadline 兜底（wall 被拨远了，uptime
/// 不受影响）。正常在线运行时两者同时到期，行为与只用单锚时完全一致。
///
/// 只在 refreshConfig() 成功（拿到新的 remainingSeconds）时重新计算；失败时这个值保持
/// 不动——这正是"断网不该让倒计时暂停，也不该被离线期间的旧读数吓得从头开始"的落地位置。
/// 详见 AppDelegate.currentTimeSessionRemaining() 的调用处。
struct TimeSessionAnchor: Equatable {
    let sessionId: String
    let uptimeDeadline: TimeInterval
    let wallDeadline: Date

    /// 两个锚点里更早到期的那个折算出的剩余秒数，不足一秒的余量进位成 1（与原先
    /// `.rounded(.up)` 的读数习惯一致），归零后钳制在 0，不返回负数。
    func remainingSeconds(now: Date = Date(), systemUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        let byUptime = uptimeDeadline - systemUptime
        let byWall = wallDeadline.timeIntervalSince(now)
        return max(0, Int(min(byUptime, byWall).rounded(.up)))
    }
}

final class BigDaddyClient: @unchecked Sendable {
    static var lastSharedInstance: BigDaddyClient?
    static let webFilterConfigChangedNotification = Notification.Name("BigDaddyWebFilterConfigChanged")
    static let credentialsInvalidNotification = Notification.Name("BigDaddyCredentialsInvalid")
    /// 短消息可能有变化（配置里的 revision 与上次拉到的不同，或约定变了）。
    /// 收到后由 MessageCenter 去拉一次对话；通知本身不带任何内容。
    static let messagesChangedNotification = Notification.Name("BigDaddyMessagesChanged")

    static let configuredBaseURL = URL(string: Bundle.main.object(forInfoDictionaryKey: "BigDaddyAPIBaseURL") as? String ?? "http://localhost:8009/api/v1")!
    let baseURL: URL
    /// 家长家长中心地址：正式 .app 由打包脚本写入 Info.plist（BigDaddyDashboardBaseURL），
    /// 裸二进制（swift run / Xcode 直接运行）退回本地 dashboard 开发端口。
    let dashboardBaseURL = URL(string: Bundle.main.object(forInfoDictionaryKey: "BigDaddyDashboardBaseURL") as? String ?? "http://localhost:4000")!
    let identity: DeviceIdentity
    var config: ClientConfig
    var lastHeartbeatDescription = Localization.string(zh: "尚未发送", en: "Not sent")
    var bindToken: String?
    /// register 响应报告本机 secret 与后端存档不一致（设备已绑定、后端拒绝换钥）。
    /// 此状态下所有签名接口都会验签失败，必须在 UI 上明确警示，引导解绑后重新绑定。
    var credentialsInvalid = false
    /// 当前时间约定的本地定锚点（nil = 没有进行中的约定）。只在 refreshConfig() 成功时
    /// 更新，刻意不进 ClientConfig/ConfigStore——它是这次响应的派生量，不是服务端策略
    /// 本身，混进会被持久化结构（Codable、整份覆盖式赋值）污染。见 TimeSessionAnchor 注释。
    var timeSessionAnchor: TimeSessionAnchor?
    /// timeSessionAnchor 当前这份是不是冷启动从磁盘恢复的、还没被任何一次成功的
    /// refreshConfig() 确认过。UI（TimeAgreementFlag）据此提示孩子"这份倒计时还没有
    /// 联系上家长的服务器"，避免看着一个来路不明、家长可能早已经改过甚至取消掉的
    /// 倒计时却毫无提示。任何一次成功的 refreshConfig() 都会把它翻回 false——不论那次
    /// 响应里到底还有没有 timeSession，都算是一次权威确认。
    var timeSessionAnchorIsFromDisk = false
    /// 最近一次成功拉取对话时服务端给的 revision。只在内存里：重启后为 nil，第一次
    /// 配置刷新必然触发一次拉取——这同时也让服务端知道"这台 Mac 的版本支持消息"。
    var lastFetchedMessagesRevision: String?
    /// 从哪一刻起连不上后端（心跳和配置拉取都算），任何一次成功就清掉。存在的理由只有
    /// 一个：限网生效期间，如果这台 Mac 长时间连不上后端，孩子没法知道"限制会不会自动
    /// 解除"——答案是不会，但沉默本身会诱使孩子以为是网络故障反复重启/重装排查。不区分
    /// 认证失败/网络错误/解析失败：三者对孩子来说是同一种体验（连不上）。
    ///
    /// 记的是时刻而不是失败次数：心跳在活跃/空闲/锁屏下节奏各不相同，次数换算不成时长；
    /// 合盖睡眠期间根本不发请求，也就不会把睡着的那几个小时算成"失联"。
    private(set) var serverUnreachableSince: Date?
    /// 心跳带回的服务端同步令牌，与 config.syncToken 不同就该重拉配置。
    private(set) var remoteSyncToken: String?

    /// 凭据失效时收不到新令牌，要一直重新登记，家长点完「修复电脑连接」才能马上恢复。
    var needsConfigSync: Bool {
        if credentialsInvalid { return true }
        guard let remoteSyncToken else { return false }
        return remoteSyncToken != config.syncToken
    }

    private func noteServerReachable() {
        serverUnreachableSince = nil
    }

    private func noteServerUnreachable() {
        if serverUnreachableSince == nil {
            serverUnreachableSince = Date()
        }
    }

    /// 当前是否有浏览器处于"自动化权限被拒"状态，随心跳上报（见 sendHeartbeat 的 metadata）。
    /// 那份被拒 bundle id 的集合归 AppDelegate 管（探测、重置、菜单入口都在那边），
    /// 这里只留一个被同步过来的布尔值——心跳在这个类里组装，总得有个地方读到它。
    var automationBlocked = false
    /// 上一次运行留下的墓碑时间戳（"上次运行没有正常结束"），由 prepareRuntime 在启动时读入。
    /// prepareRuntime 在主线程写、sendHeartbeat 在（可能是后台的）Task 里取走，与 SwitchCounter
    /// 是同一类读写竞争，一律经 previousCrashLock 访问。
    private var previousCrashAt: Date?
    private let previousCrashLock = NSLock()
    private let switchCounter = SwitchCounter()
    private var switchObserver: NSObjectProtocol?
    /// 切换 App 后"即时上报"的防抖任务：把快速连切合并成一次发送
    private var switchHeartbeatWork: DispatchWorkItem?

    /// identity 可注入：单元测试传一个固定值，就不会去读写本机真实的
    /// ~/Library/Application Support/BigDaddy/device-secret，也不会调 ioreg 取硬件 UUID。
    /// baseURL 同理：测试指向本机的假服务端。
    init(identity: DeviceIdentity = IdentityStore.load(), baseURL: URL = BigDaddyClient.configuredBaseURL) {
        self.identity = identity
        self.baseURL = baseURL
        var restored = ConfigStore.load() ?? ClientConfig()
        // 磁盘上存下来的（完整 ClientConfig 里那份）timeSession 一律作废。
        //
        // ConfigStore 持久化的是整个 ClientConfig，timeSession 会连着它那个"服务端在响应
        // 那一刻算出的" remainingSeconds 一起落盘，而这个数字**只在落盘那一瞬间成立**。
        // 从落盘到下次冷启动之间会流逝任意长的墙钟时间（关机一整晚很常见），复用它就等于
        // 凭空复活一个早已到点的约定：家长昨晚 20:00 设了 30 分钟，孩子 20:10 合盖关机
        // （落盘 remainingSeconds=1200），次日早上 7:00 开机、Wi-Fi 还没连上导致
        // refreshConfig() 失败——若不清掉，客户端会拿着这份隔夜快照下拉旗帜、显示"剩余
        // 20:00"并开始倒数，而服务端早在昨晚就把它判成 EXPIRED 了。
        //
        // 只清这一份，不动内存：进程运行期间 refreshConfig() 失败时保留内存里的上一份
        // timeSession 是**正确**的（墙钟语义下时间照流，断网不该让倒计时暂停），有问题的
        // 只是磁盘往返跨越的那段不可知时长。
        restored.timeSession = nil

        // 单独存的 TimeSessionAnchorStore 记的是绝对墙钟时刻（wallDeadline），不是
        // remainingSeconds，跨关机一整晚依然成立——这正是它能安全恢复、而上面那份不能
        // 的原因。已经过期的直接丢弃（清盘），不在这里悄悄推进任何状态；还没过期的
        // 用它重建一份最小的 TimeSession 塞回 config，让 AppDelegate 现有的
        // syncTimeSessionState() 按老路径自然识别出"有一个进行中的约定"并弹出旗帜——
        // 旗帜会标注"尚未同步"，直到下一次成功的 refreshConfig() 用服务端权威值覆盖它
        // （见 timeSessionAnchorIsFromDisk）。
        if let persisted = TimeSessionAnchorStore.load() {
            let remaining = persisted.wallDeadline.timeIntervalSinceNow
            if remaining > 0 {
                let roundedRemaining = Int(remaining.rounded(.up))
                timeSessionAnchor = TimeSessionAnchor(
                    sessionId: persisted.sessionId,
                    uptimeDeadline: ProcessInfo.processInfo.systemUptime + Double(roundedRemaining),
                    wallDeadline: persisted.wallDeadline
                )
                restored.timeSession = TimeSession(
                    sessionId: persisted.sessionId,
                    grantedSeconds: persisted.grantedSeconds,
                    remainingSeconds: roundedRemaining,
                    note: persisted.note
                )
                timeSessionAnchorIsFromDisk = true
            } else {
                TimeSessionAnchorStore.clear()
            }
        }

        self.config = restored
        BigDaddyClient.lastSharedInstance = self
        PendingQueue.trustedNow = { [weak self] in
            self?.trustedTimeReference.map { TrustedClock.now(reference: $0) }
        }
    }

    var configFilePath: String {
        ConfigStore.configFileURL.path
    }

    /// 是否有可用通知渠道（决定是否单独发送截图）
    var hasScreenshotDestination: Bool {
        config.screenshotEnabled
    }

    /// 屏幕录制权限的唯一判定入口，只信 `CGPreflightScreenCaptureAccess()`。
    /// 曾经在这里（以及绑定流程的权限自检里）用"CGDisplayCreateImage 1x1 截屏是否
    /// 非空"做兜底，但实测该调用在没有权限的进程里也返回非空——10.15 起无权限时
    /// 系统只是把窗口内容替换成壁纸合成图，并不失败（该 API 在 macOS 15 已被废除，
    /// 仅因部署目标是 macOS 12 才还能编译）。兜底恒真等于永远报"有权限"，反而掩盖
    /// 真实缺权：菜单栏的缺权警示永远不亮、心跳里的 screenRecordingGranted 恒为 true。
    func hasScreenRecordingAccess() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// "从这一刻起重新开始计算空闲"的时间下限。唤醒/解锁时被推到当下（见 noteActivityFloor）。
    ///
    /// 为什么需要它：`CGEventSource.secondsSinceLastEventType` 返回的是**墙钟**意义上
    /// "距上次输入过了多久"，睡眠时间也照算。合盖一夜再打开，这个值是 10 小时，于是唤醒后
    /// 立刻触发的那次心跳会判定 IDLE 并把下一次心跳排到 15 分钟后——孩子这时候已经在用
    /// 电脑了，家长端却显示"空闲"，而且要等最长 15 分钟才纠正。这正是产品设计文档里
    /// "一旦检测到用户输入，立刻恢复常规节奏"承诺过、但此前并未实现的那一段。
    ///
    /// 初值必须是 `.distantPast` 而不是 `Date()`：这个下限只该在"刚发生过一次唤醒/解锁"
    /// 时才生效。如果初始化成"此刻"，会让**任何一次进程启动**（不只是睡眠唤醒——崩溃后
    /// 自动重启、Sparkle 更新后重开、单纯的开机自启）在最初 idleThresholdSeconds 内把
    /// `isIdle` 恒判定为 false：哪怕孩子已经离开了一整夜、进程是凌晨自动重启的，`sinceFloor`
    /// （刚启动，几乎是 0）会在 min() 里压过真实的 `sinceLastInput`，让"分明空闲"的这段
    /// 时间被误报成"活跃"。用 `.distantPast` 做哨兵值，`sinceFloor` 在从未唤醒过的整个
    /// 进程生命周期里恒为一个天文数字，min() 永远退化成单纯的 `sinceLastInput`——直到
    /// 真的发生一次 noteActivityFloor() 调用，这个下限才第一次有意义。
    private var activityFloor = Date.distantPast

    /// 把"空闲计时"的起点重置到当下。唤醒、解锁这类系统事件意味着有人回到了机器前，
    /// 即便此刻还没有产生第一个键鼠事件，也不该继续沿用睡眠期间累积的空闲时长。
    func noteActivityFloor() {
        activityFloor = Date()
    }

    var isIdle: Bool {
        // 之前只看 .mouseMoved，只打字不动鼠标会被误判为空闲。改用 kCGAnyInputEventType
        // （rawValue ~0，即 CGEventSourceSecondsSinceLastInputEvent 的语义）覆盖键盘/
        // 鼠标/触控板等全部输入类型。
        let anyInputEventType = CGEventType(rawValue: ~UInt32(0))!
        let sinceLastInput = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInputEventType)
        // 取两者较小值：睡眠/锁屏期间累积的"无输入"时长不该在唤醒后立刻算成空闲，
        // 但唤醒后如果确实一直没人动，过了 idleThresholdSeconds 依然会正常转入空闲。
        let sinceFloor = Date().timeIntervalSince(activityFloor)
        return Self.isIdle(secondsWithoutInput: min(sinceLastInput, sinceFloor),
                           threshold: config.idleThresholdSeconds,
                           displaySleepPrevented: displaySleepAssertion()?.prevented,
                           audioActive: systemAudioActive())
    }

    /// 几分钟没碰键鼠不等于人走了：全屏看视频就是这样，而空闲会让定时截图和使用时长一起停掉。
    /// 所以"有程序在阻止息屏，同时系统正在出声"时仍算在用。两条缺一不可：只看阻止息屏会被
    /// caffeinate 这类保持唤醒的工具骗过，只看出声会把放着音乐走开也算成在用。
    ///
    /// 两个信号只在本机用来判断空闲，不随心跳上报；没到空闲阈值时根本不读。
    static func isIdle(secondsWithoutInput: Double, threshold: Int,
                       displaySleepPrevented: @autoclosure () -> Bool?,
                       audioActive: @autoclosure () -> Bool?) -> Bool {
        guard secondsWithoutInput > Double(threshold) else { return false }
        return !(displaySleepPrevented() == true && audioActive() == true)
    }

    func prepareRuntime() {
        // 墓碑还在 ⇒ 上一次运行没走到"退休墓碑"那一步（正常退出和已确认上报的强杀都会退休它），
        // 也就是没有正常结束。文件里的时间戳是上次运行最后一次刷新的时刻（见 touchRuntimeLock），
        // 即"最后一次确认在线"，据此向后端补报。
        if let data = try? Data(contentsOf: Self.lockFileURL),
           let value = String(data: data, encoding: .utf8),
           let timestamp = TimeInterval(value) {
            previousCrashLock.lock()
            previousCrashAt = Date(timeIntervalSince1970: timestamp)
            previousCrashLock.unlock()
        }
        touchRuntimeLock()
        startActivitySwitchTracking()
    }

    /// 前台应用切换跟踪：每次切到另一个 App 时 ① 计数（喂给 dashboard「简报」的切换
    /// 频率图）② 安排一次即时上报，让本次切换近实时在家长端出现一条记录。只跟踪"切到
    /// 另一个 App"，不涉及同一 App 内切窗口/切标签页（那需要给每个运行中的 App 挂
    /// AXObserver，覆盖面还不完整，暂不做）。
    private func startActivitySwitchTracking() {
        guard switchObserver == nil else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        switchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            // 弹任何 NSAlert（绑定码/关于/凭据失效/退出密码……）都要求 BigDaddy 自己短暂
            // 变成 active app（key window 的前提），不过滤的话孩子每次跟客户端自身界面
            // 交互都会被误记成"切换到了 BigDaddy"，污染 switchCount 和审计日志；
            // 切到系统锁屏/登录窗口（loginwindow）同理不属于用户切换前台应用。
            if let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               activated.processIdentifier == ownPID
                || activated.bundleIdentifier == "com.apple.loginwindow"
                || activated.localizedName == "loginwindow" {
                return
            }
            self.switchCounter.increment()
            self.scheduleSwitchHeartbeat()
        }
    }

    /// 切换 App 触发的即时上报，带一个防抖窗口：快速 alt-tab 连切时只在切换停下来后
    /// 发一次，把一串连切合并成一条上报（该次心跳的 switchCount 会如实带上这串的次数）。
    /// 既让"切换后近实时出现记录"成立，又不至于每激活一次就打一个请求造成请求风暴。
    private func scheduleSwitchHeartbeat() {
        switchHeartbeatWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 用 APP_SWITCH 事件而非 HEARTBEAT，让家长在审计日志里能把"切换应用"与
            // 周期性心跳区分开；后端 deriveStatus 仍把它当活跃信号（→ ONLINE）。
            Task { await self.sendHeartbeat(event: .appSwitch) }
        }
        switchHeartbeatWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    /// 非破坏性读取：调用方据此判断"上次是否异常终止"（例如写一条本机审计日志），不改变状态。
    /// 注意不要用它去组装上报字段——那要走 takePreviousCrashForReporting()。
    var detectedPreviousCrash: Date? {
        previousCrashLock.lock()
        defer { previousCrashLock.unlock() }
        return previousCrashAt
    }

    /// 取走墓碑时间戳，交给这一次心跳携带。
    ///
    /// 是"取走"而不是"读取"：同一时刻可能有好几条心跳在飞（启动那一刻的 START、周期心跳、
    /// 切换应用的即时上报），谁都读得到的话同一次异常终止会被上报好几遍，库里堆出一串
    /// previous_crash_at 相同的记录。取走之后只有这一条心跳带着它。
    ///
    /// 清空的时机也随之定死在 sendHeartbeat 内部：**送达后端或写入补发队列都算已经持久
    /// 记录**（PendingQueue 是落盘的加密队列，见其注释），只有被后端明确拒绝、既没落库
    /// 也没进队列时才放回去重试（见 restorePreviousCrash）。此前是由调用方"仅在心跳成功
    /// 时清空"，离线启动时这个时间戳会一直留在内存里，被本次会话往后的每一条心跳反复带上。
    private func takePreviousCrashForReporting() -> Date? {
        previousCrashLock.lock()
        defer { previousCrashLock.unlock() }
        let value = previousCrashAt
        previousCrashAt = nil
        return value
    }

    /// 这条心跳被后端明确拒绝（401），既没落库也没进补发队列——把墓碑时间戳放回去，交给
    /// 下一条心跳重试，否则这次异常终止就被无声丢弃了（它只存在于内存里：启动时读出后，
    /// 磁盘上的墓碑已经被本次运行的时间戳覆盖）。
    private func restorePreviousCrash(_ crashedAt: Date) {
        previousCrashLock.lock()
        defer { previousCrashLock.unlock() }
        // 正常情况下一次运行只会有一个墓碑时间戳；万一期间已经写进了别的值，以新值为准。
        if previousCrashAt == nil {
            previousCrashAt = crashedAt
        }
    }

    /// 签名接口（心跳/config/commands/verify-exit/screenshot）收到 401 时调用：说明本机
    /// 手上的指纹+secret 当下已经过不了 BigDaddyDeviceAuthService 的认证（设备被解绑后又
    /// 整条数据库记录被删掉就是这种情况），和 register() 报告 credentialsValid=false 是
    /// 同一件事——把它标成失效，下一轮 pollConfigForChildVisibility 就会自动改走 register()
    /// 去问权威状态，而不是让签名请求继续静默失败、本地 bound 状态永远卡在旧值上。
    private func markCredentialsInvalid() {
        let wasInvalid = credentialsInvalid
        credentialsInvalid = true
        if !wasInvalid {
            NSLog("BigDaddy: signed request rejected as unauthorized (401); marking credentials invalid, will retry via register()")
            NotificationCenter.default.post(name: Self.credentialsInvalidNotification, object: self)
        }
    }

    func register() async {
        let body: [String: Any] = [
            "deviceFingerprint": identity.fingerprint,
            "deviceSecretHash": identity.secretHash,
            "appVersion": AppVersion.current,
            "hostname": Host.current().localizedName ?? "Mac",
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString
        ]
        if let data = try? await request(path: "/bigdaddy/client/register", method: "POST", body: body, signed: false),
           let response = try? JSONDecoder.bigDaddy.decode(ApiResponse<DeviceResponse>.self, from: data) {
            self.bindToken = response.data.bindToken
            let wasInvalid = self.credentialsInvalid
            self.credentialsInvalid = response.data.credentialsValid == false
            if self.credentialsInvalid && !wasInvalid {
                NSLog("BigDaddy: device secret rejected by backend (device is bound); signed requests will fail until re-bind")
            }
            // register 不走设备签名，是验签通道失效时唯一可靠的绑定状态来源。
            // 向两个方向同步：后端确认已解绑就立即翻转本地状态；后端确认已绑定但
            // 本地认为未绑定时（本地凭据文件丢失后的常见情形）也立即修正。config.bound
            // 本身不携带守护策略，完整配置等凭据恢复后由 refreshConfig 补全。
            let remoteBound = response.data.bound ?? (response.data.boundAt != nil)
            if config.bound != remoteBound {
                config.bound = remoteBound
                if !remoteBound {
                    config.hasPendingCommand = false
                }
                ConfigStore.save(config)
                NotificationCenter.default.post(
                    name: Self.webFilterConfigChangedNotification,
                    object: self
                )
            }
        }
    }

    @discardableResult
    func refreshConfig() async -> ConfigRefreshResult {
        let data: Data
        do {
            data = try await request(path: "/bigdaddy/client/config", method: "GET", body: nil, signed: true)
        } catch let error as BigDaddyAPIError where error.isAuthFailure {
            markCredentialsInvalid()
            noteServerUnreachable()
            return .failed
        } catch {
            noteServerUnreachable()
            return .failed
        }
        guard let response = try? JSONDecoder.bigDaddy.decode(ApiResponse<ClientConfig>.self, from: data) else {
            noteServerUnreachable()
            return .failed
        }
        noteServerReachable()
        let previous = config
        let remote = response.data
        if remote.bound {
            // 已绑定：后端配置是权威策略，完整应用并持久化
            config = remote
            ConfigStore.save(config)
            // 这里只让慢速补发停下，不动队列：心跳响应同样带着水位线，下一拍就会处理。
            if let cutoffMs = remote.backfillDiscardBeforeEpochMillis,
               BackfillCancelState.needsHandling(cutoffMs) {
                recordRequestedDiscard(cutoffMs)
            }
        } else {
            // 未绑定只是连接性/绑定状态信号，不是权威策略——不能用它整体覆盖本地
            // 配置（哪怕是"曾经绑定、现在被解绑"这种状态转换），只更新 bound 相关
            // 字段。此前的实现在这个转换时会执行 config = ClientConfig()，把整份
            // 本地配置重置为默认值，是对规格明确要求的违反。
            config.bound = false
            config.hasPendingCommand = false
            config.backfillDiscardBeforeEpochMillis = nil
            config.syncToken = remote.syncToken
            ConfigStore.save(config)
        }
        if config.webFilter != previous.webFilter || config.bound != previous.bound {
            NotificationCenter.default.post(
                name: Self.webFilterConfigChangedNotification,
                object: self
            )
        }
        // 定锚：只在这次成功刷新真的带回了一份 timeSession 时才重新计算，且只信
        // remote.timeSession——未绑定分支里 config.timeSession 保留的是绑定时期的
        // 陈旧快照（见上面的分支注释），不能拿它定锚。刷新失败（早于此处已 return）
        // 时 timeSessionAnchor 保持不动，这正是"断网时倒计时按墙钟继续走、不暂停也
        // 不被旧读数拽回起点"的落地位置，见 TimeSessionAnchor 类注释。
        //
        // 这次刷新一旦成功，不论有没有 timeSession，都是一次对当前状态的权威确认——
        // timeSessionAnchorIsFromDisk 必须翻回 false，让 UI 摘掉"尚未同步"的提示；
        // 磁盘上的持久化锚点也要跟着同步：有会话就覆盖成最新的 wallDeadline，没有
        // 就清掉，不留一份将来某次离线冷启动会被错误复活的旧记录。
        timeSessionAnchorIsFromDisk = false
        if remote.bound, let session = remote.timeSession {
            let wallDeadline = Date().addingTimeInterval(Double(session.remainingSeconds))
            timeSessionAnchor = TimeSessionAnchor(
                sessionId: session.sessionId,
                uptimeDeadline: ProcessInfo.processInfo.systemUptime + Double(session.remainingSeconds),
                wallDeadline: wallDeadline
            )
            TimeSessionAnchorStore.save(PersistedTimeSessionAnchor(
                sessionId: session.sessionId,
                wallDeadline: wallDeadline,
                grantedSeconds: session.grantedSeconds,
                note: session.note
            ))
        } else {
            timeSessionAnchor = nil
            TimeSessionAnchorStore.clear()
        }
        // 清掉孩子在本机用验证码打下的关闭覆盖，让家长策略重新生效。只在覆盖确实生效时
        // 才判断——isEnabled 已经是 true 时这个决定毫无意义，没必要跑。
        if !ContinuityModePreference.isEnabled,
           ContinuityModeController.shouldClearOverride(
               remoteContinuityMode: config.continuityMode,
               previousContinuityMode: previous.continuityMode,
               remoteUpdatedAt: config.continuityModeUpdatedAt,
               overrideBaseline: ContinuityModePreference.overrideBaseline
           ) {
            ContinuityModePreference.isEnabled = true
            ContinuityModePreference.overrideBaseline = nil
        }
        ContinuityModeController.sync(enabled: config.continuityMode && ContinuityModePreference.isEnabled)
        // 约定开始/结束/延长会改变孩子能不能申请、申请的是"延长"还是"新开"，而这些变化
        // 不会让消息的 revision 变，所以约定一变也重拉一次对话。
        if remote.bound, let messaging = remote.messaging,
           messaging.revision != lastFetchedMessagesRevision || config.timeSession != previous.timeSession {
            NotificationCenter.default.post(name: Self.messagesChangedNotification, object: self)
        }
        return config != previous ? .successChanged : .successUnchanged
    }

    /// 解除绑定时重置本地配置：将 bound 设为 false，清空家长通知渠道、网页黑名单、时间约定等敏感配置
    func resetConfigOnUnbind() {
        config.bound = false
        config.hasPendingCommand = false
        config.screenshotEnabled = false
        config.notificationChannels = NotificationChannels()
        config.webFilter = WebFilterConfiguration()
        config.timeSession = nil
        config.continuityMode = false
        config.continuityModeUpdatedAt = nil
        config.boundToEmailMasked = nil
        config.messaging = nil
        config.backfillDiscardBeforeEpochMillis = nil
        lastFetchedMessagesRevision = nil
        BackfillCancelState.clear()
        
        // newly added fields
        config.aiEnabled = false
        config.allowScreenshotAiProcessing = false
        config.hasExitPassword = false
        config.screenshotIntervalMins = 5
        config.compressQuality = 0.6
        config.compressMaxWidth = 1280
        config.heartbeatActiveSeconds = 30
        config.heartbeatIdleSeconds = 60
        config.idleThresholdSeconds = 180
        
        ConfigStore.save(config)
        NotificationCenter.default.post(
            name: Self.webFilterConfigChangedNotification,
            object: self
        )
    }

    /// 联网软件清单里给家长看的名字。过滤扩展只知道签名身份和程序路径，名字在这里按
    /// 孩子这台 Mac 的系统语言从 bundle 里读；读不到就用签名标识符的最后一段。
    ///
    /// 嵌在别的 App 里的程序（辅助进程、内置命令行工具）写成"外层 App · 内层文件名"：
    /// 只看它自己的 Info.plist 会出现两种误导——ChatGPT 内置的 CodexCLI.app 也自称"ChatGPT"，
    /// Cursor 的辅助进程在 Info.plist 里只叫"Electron Helper (Plugin)"，家长看不出它属于谁。内层用文件名
    /// 而不是 Info.plist 里的名字，正是因为后者可能就是外层 App 的名字。内层名字已经带着外层
    /// 名字的（"Google Chrome Helper"）保持原样。
    static func displayName(atPath path: String?, fallback identifier: String,
                            bundleName: (String) -> String? = bundleName(atPath:)) -> String {
        let fallbackName = identifier.split(separator: ".").last.map(String.init) ?? identifier
        guard let path else { return fallbackName }
        guard let hostPath = hostAppPath(of: path), let hostName = bundleName(hostPath) else {
            return bundleName(path) ?? fallbackName
        }
        let innerName = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return innerName.localizedCaseInsensitiveContains(hostName) ? innerName : "\(hostName) · \(innerName)"
    }

    /// 程序所在的最外层 App（`/Applications/Vivaldi.app/Contents/Frameworks/Vivaldi Helper.app`
    /// → `/Applications/Vivaldi.app`）。程序本身就是最外层 App 或不在任何 App 里时为 nil。
    static func hostAppPath(of path: String) -> String? {
        let components = (path as NSString).pathComponents
        guard let outerIndex = components.firstIndex(where: { $0.hasSuffix(".app") }),
              outerIndex < components.count - 1 else { return nil }
        return NSString.path(withComponents: Array(components[...outerIndex]))
    }

    static func bundleName(atPath path: String) -> String? {
        let bundle = Bundle(path: path)
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let raw = (bundle?.localizedInfoDictionary?[key] ?? bundle?.infoDictionary?[key]) as? String {
                let name = visibleText(raw)
                if !name.isEmpty { return name }
            }
        }
        return nil
    }

    /// 去掉不可见的格式字符（Unicode Cf 类，如方向标记 U+200E）和首尾空白。WhatsApp 的显示名
    /// 就以 U+200E 开头：看不见，却会让家长端按名字排序、搜索时对不上。
    static func visibleText(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .format }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 浏览器不能设成随时可以联网，否则网站规则形同虚设。
    ///
    /// 判据与系统设置里「默认网页浏览器」的候选条件一致：既声明能打开 http 和 https 链接，
    /// 又声明能打开 HTML 文档。只看链接不够——ChatGPT 这类软件为了接住网页跳转也会登记
    /// http/https，但它不是拿来上网的。HTML 有三种写法：UTI（Chrome 系）、扩展名或 MIME（Safari）。
    static func isWebBrowser(infoDictionary info: [String: Any]?) -> Bool {
        let urlTypes = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = Set(urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String] ?? []).map { $0.lowercased() } })
        guard schemes.isSuperset(of: ["http", "https"]) else { return false }

        let documentTypes = info?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        return documentTypes.contains { type in
            let contentTypes = type["LSItemContentTypes"] as? [String] ?? []
            let extensions = (type["CFBundleTypeExtensions"] as? [String] ?? []).map { $0.lowercased() }
            let mimeTypes = (type["CFBundleTypeMIMETypes"] as? [String] ?? []).map { $0.lowercased() }
            return contentTypes.contains("public.html")
                || extensions.contains("html") || extensions.contains("htm")
                || mimeTypes.contains("text/html")
        }
    }

    /// 程序本身是浏览器，或者它嵌在浏览器里，都算浏览器。Chrome、Vivaldi、Brave 的网络请求
    /// 实际由辅助进程发出（"Vivaldi Helper"），辅助进程自己的 Info.plist 不声明能打开网页；
    /// 只看它自己，家长就能把它设成随时可以联网，整个浏览器随之绕过网站规则。
    static func isWebBrowser(atPath path: String?,
                             infoDictionary: (String) -> [String: Any]? = { Bundle(path: $0)?.infoDictionary }) -> Bool {
        guard let path else { return false }
        return isWebBrowser(infoDictionary: infoDictionary(path))
            || hostAppPath(of: path).map { isWebBrowser(infoDictionary: infoDictionary($0)) } == true
    }

    func reportWebFilterStatus(_ report: WebFilterStatusReport) async {
        guard config.bound, !credentialsInvalid else { return }
        var body: [String: Any] = [
            "systemExtensionState": report.systemExtensionState.rawValue,
            "policySchemaVersion": report.policySchemaVersion,
            "enforcementState": report.enforcementState.rawValue,
            "requestedRevision": report.requestedRevision,
            "appliedRevision": report.appliedRevision,
            "ruleCount": report.ruleCount,
            "allowedRuleCount": report.allowedRuleCount,
            "accessRequests": report.accessRequests.map { request in
                [
                    "domain": request.domain,
                    "lastBlockedAt": BigDaddyDateFormatter.iso8601.string(from: request.lastBlockedAt),
                    "count": request.count,
                    "hosts": request.hosts,
                ]
            }
        ]
        body["appRuleCount"] = report.appRuleCount
        body["appActivity"] = report.appActivity.map { activity in
            var item: [String: Any] = [
                "signingIdentifier": activity.signingIdentifier,
                "displayName": Self.displayName(atPath: activity.bundlePath, fallback: activity.signingIdentifier),
                "browser": Self.isWebBrowser(atPath: activity.bundlePath),
                "localProxy": activity.localProxy,
                "lastSeenAt": BigDaddyDateFormatter.iso8601.string(from: activity.lastSeenAt),
                "connectionCount": activity.connectionCount,
                "blockedCount": activity.blockedCount,
            ]
            if let team = activity.teamIdentifier {
                item["teamIdentifier"] = team
            }
            return item
        }
        if let lastAppliedAt = report.lastAppliedAt {
            body["lastAppliedAt"] = BigDaddyDateFormatter.iso8601.string(from: lastAppliedAt)
        }
        if let error = report.error {
            body["error"] = error
        }
        do {
            _ = try await request(
                path: "/bigdaddy/client/web-filter/status",
                method: "POST",
                body: body,
                signed: true
            )
        } catch let error as BigDaddyAPIError where error.isAuthFailure {
            markCredentialsInvalid()
        } catch {
            NSLog("BigDaddy: web filter status report failed: \(error.localizedDescription)")
        }
    }

    /// 记录最近一次截图时间，随心跟上报
    private var lastScreenshotAt: Date?

    // 客户端不再计算 appType：后端 AI 日报按 activeAppName 用自己更全的词表重新分类
    // （见 BigDaddyService.classifyAppCategory），客户端这份既没人消费、词表又窄，已移除。

    /// 发送心跳。返回是否成功送达后端，供强杀/退出等需要"确认上报后才清理本地状态"的调用方判断。
    ///
    /// - Parameter filterExtensionSurvivedGap: 仅在补报"上次运行没有正常结束"的那次 START
    ///   心跳上才有意义，其余调用方一律留 nil。见 WebFilterController.extensionSurvivedGap
    ///   的注释——这是内容过滤系统扩展能否证明"本机在那段空窗期里其实一直通电在线"的
    ///   事后取证信号，nil 表示问不出来（不代表"否"）。
    private let activityInfoCollector = ActivityInfoCollector()

    @discardableResult
    func sendHeartbeat(event: EventType, filterExtensionSurvivedGap: Bool? = nil, isPing: Bool = false) async -> Bool {
        // 墓碑刷成"此刻仍然在线"。放在函数最前面（第一个 await 之前）是刻意的：正常退出/
        // 强杀路径会在发完这条心跳后退休墓碑，刷新必须发生在退休之前，不能被下面那些
        // 可能很慢的采集调用推到退休之后（真会推过去时由退休标记兜底，见 touchRuntimeLock）。
        touchRuntimeLock()
        // 凭据已知失效（register() 报过 credentialsValid=false）时，签名请求注定会被
        // BigDaddyDeviceAuthService 拒绝——不再徒劳重试，等下一轮 register() 恢复。
        guard !credentialsInvalid else { return false }
        let version = AppVersion.current
        let activeApp = Self.currentActiveAppName()
        // 固定事件发生时间；慢采集或网络重试不能把旧事件排到后来的锁屏/睡眠之后。
        let occurredAt = trustedNow
        let windowTitle: String
        let activeUrl: String
        if !isPing && event.needsActivityDetails {
            (windowTitle, activeUrl) = await activityInfoCollector.capture { [self] in
                self.activeWindowInfo()
            }
        } else {
            // 电源、会话、空闲以及存活 ping 事件必须能在系统退出/睡眠前发送，不等待浏览器 Apple Event。
            (windowTitle, activeUrl) = ("", "")
        }
        // 先取走计数并清零，即便这次心跳发送失败被塞进 PendingQueue 重试，这个区间的
        // 切换次数也已经落进这份 body 里，不会因为重试而重复计数或者丢失。
        let switchCount = switchCounter.takeAndReset()
        // 同理取走墓碑时间戳：这条心跳是它唯一的携带者（见 takePreviousCrashForReporting）
        let reportedCrashAt = takePreviousCrashForReporting()
        let queueSummary = PendingQueue.summary()
        let queueDepth = queueSummary?.totalCount ?? 0

        var body: [String: Any] = [
            "appVersion": version,
            "eventType": event.rawValue,
            "lastHeartbeatAt": BigDaddyDateFormatter.iso8601.string(from: occurredAt),
            "activeAppName": activeApp,
            "activeWindowTitle": windowTitle,
            "activeUrl": activeUrl,
            "switchCount": switchCount,
            "previousCrashAt": reportedCrashAt.map { BigDaddyDateFormatter.iso8601.string(from: $0) } ?? NSNull(),
            "reportedAt": BigDaddyDateFormatter.iso8601.string(from: occurredAt),
            "ping": isPing,
            // 本机时区（IANA 名）。家长中心的日报按它划"昨天"、每日简报按它对钟点；
            // 每次心跳都带，孩子带着电脑出国、改了系统时区，下一次心跳就跟上。
            "timeZone": TimeZone.current.identifier,
            "metadata": [
                "screenRecordingGranted": hasScreenRecordingAccess(),
                "accessibilityGranted": AXIsProcessTrustedWithOptions(nil),
                // 浏览器 URL 这次为什么没拿到（NOT_APPLICABLE 表示前台不是浏览器、一切正常）。
                // 与上面两个权限位同样每次心跳都带，家长端才能在"这条日志没有链接"的当下
                // 立刻说清是缺授权还是浏览器没开窗口，而不是只看到一段没有链接的纯文本。
                "urlUnavailableReason": lastUrlUnavailableReason.rawValue,
                "browserBundleId": lastBrowserBundleID as Any? ?? NSNull(),
                // 是否有浏览器确实被拒过自动化授权。上面两个字段说的是"这一条记录为什么
                // 没有网址"，这个说的是"这台机器现在有没有一项待修的授权"——家长端的
                // 开通引导要靠它给「在孩子的 Mac 上完成授权」那一步打勾，那一步只能由
                // 坐在孩子电脑前的人完成，家长自己看不到任何进度。
                //
                // 注意它是 blocked 不是 granted：客户端只有在真的尝试读取并被系统拒绝时
                // 才知道这件事，孩子一次浏览器都没开的话无从证明"已授权"。false 的含义
                // 是"目前没有发现问题"。
                "automationBlocked": automationBlocked,
                // 开机自动启动的当前状态位：与权限位一样每次心跳都上报，家长端因此始终
                // 能在服务端看到本机是否仍会开机自启，不必依赖"关闭那一刻"的单次事件
                // 能否送达（那次事件可能因断网落进 PendingQueue 延迟补发）。
                // launchAtLoginEnabled 是本机"意图"（客户端偏好），launchAtLoginOsStatus 是
                // OS 层"实际"状态：两者不一致（如 enabled + notRegistered）即意味着有人在
                // 系统设置的登录项里手动关掉了自启——这是 App 内验证码开关拦不住的绕过，
                // 家长端应据此告警。连续性模式打开期间 KeepAlive agent 强制 RunAtLoad，
                // 本地偏好管不到，此时意图按"开启"上报，免得与 OS 状态 enabled 凭空分叉。
                "launchAtLoginEnabled": LaunchAtLoginPreference.isEnabled || ContinuityModeController.isActive,
                "launchAtLoginOsStatus": LaunchAtLoginController.osLevelStatusDescription,
                // 连续性模式：continuityModeEnabled 是家长配置的意图（config.continuityMode），
                // continuityModeOsStatus 是本机 launchd KeepAlive 的实际状态。孩子用验证码
                // 在本机关闭后，两者会分叉，家长端应据此告警。
                "continuityModeEnabled": config.continuityMode,
                "continuityModeOsStatus": ContinuityModeController.osLevelStatusDescription,
                // 还有多少条断网期间的记录尚未补传。家长端据此显示"正在补传 N 条"——
                // 限速补发要花几十分钟，没有这个数字的话家长只会看到时间线在自己眼前
                // 不断长出新内容，读起来像系统在乱跳。
                "pendingQueueDepth": queueDepth,
                "livePendingQueueDepth": queueDepth,
                "livePendingQueueSummary": queueSummary?.toMetadataPayload() ?? NSNull(),
                // 自动更新的下载源有没有从官网 CDN 退到直连 GitHub（见 UpdateFeedState）。
                // 这是一件**只有孩子那台机器知道、而且没有任何人会看到**的事：退化只影响
                // 后台静默更新，界面上不会有任何提示。不上报的话，一次 CDN 故障的表现就是
                // 一批设备悄无声息地停在旧版本上，而没有任何信号指向原因。
                //
                // 三个字段配合着看：usingFallback 是瞬时值（切换是翻转式的，可能恰好抓在
                // 用主 feed 那一轮）；lastSwitchAt 才是"最近还在反复切换"的可靠依据；
                // lastErrorCode 说明栽在哪一步（取 feed / 解析 / 下载）。
                "updateFeedUsingFallback": UpdateFeedState.usingFallback,
                "updateFeedLastSwitchAt": UpdateFeedState.lastSwitchAt
                    .map { BigDaddyDateFormatter.iso8601.string(from: $0) } ?? NSNull(),
                "updateFeedLastErrorCode": UpdateFeedState.lastErrorCode as Any? ?? NSNull(),
                // 只在补报上次异常终止的那条 START 心跳上才非 nil，见本函数参数文档。
                "filterExtensionSurvivedGap": filterExtensionSurvivedGap as Any? ?? NSNull()
            ]
        ]
        // 如果有截图记录，一并上报
        if let lastShot = lastScreenshotAt {
            body["lastScreenshotAt"] = BigDaddyDateFormatter.iso8601.string(from: lastShot)
        } else {
            body["lastScreenshotAt"] = NSNull()
        }
        do {
            let data = try await request(path: "/bigdaddy/client/heartbeat", method: "POST", body: body, signed: true, timeout: 10)
            noteServerReachable()
            var discardCutoffMs: Int64?
            if let response = try? JSONDecoder.bigDaddy.decode(ApiResponse<HeartbeatResponse>.self, from: data) {
                if let pending = response.data.hasPendingCommand {
                    config.hasPendingCommand = pending
                }
                remoteSyncToken = response.data.syncToken
                noteServerClock(response.data.serverEpochMillis)
                discardCutoffMs = response.data.backfillDiscardBeforeEpochMillis
            }
            lastHeartbeatDescription = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            if let cutoffMs = discardCutoffMs, BackfillCancelState.needsHandling(cutoffMs) {
                recordRequestedDiscard(cutoffMs)
                if event != .sleep {
                    Task { await self.processBackfillDiscardIfNeeded(cutoffEpochMillis: cutoffMs) }
                }
            } else if event != .sleep && PendingQueue.depth > 0 {
                // 实时心跳刚刚成功 ⇒ 通往后端的整条链路此刻是通的。这是补发最可靠的触发点：
                // 强制门户、DNS 黑洞、后端 5xx 这些"网络路径始终 satisfied"的故障恢复时，
                // NWPathMonitor 不会给出任何信号，只有这里能发现"可以开始补了"。
                // 补发是独立任务，不阻塞本次心跳返回。
                Task { await self.startBackfillIfNeeded() }
            }
            return true
        } catch let error as BigDaddyAPIError where error.isAuthFailure {
            // 服务器明确拒绝（设备已不存在/签名过不了），不是网络抖动，
            // 重试也不会成功——不进补发队列，改走 credentialsInvalid 恢复路径。
            NSLog("BigDaddy: heartbeat rejected (401): \(error.errorDescription ?? "")")
            markCredentialsInvalid()
            noteServerUnreachable()
            // 这条 body 被丢弃了，墓碑时间戳还没有任何持久记录：放回去交给下一条心跳
            if let reportedCrashAt { restorePreviousCrash(reportedCrashAt) }
            return false
        } catch let error as BigDaddyAPIError where error.isRateLimited {
            // 被限流：这条事件照样要进队列（不能丢），但要顺带让补发一起退避——
            // 实时上报的优先级高于补发历史，撞到 429 说明当下额度已经吃紧了。
            NSLog("BigDaddy: heartbeat rate limited, queuing for backfill: \(error.errorDescription ?? "")")
            noteRateLimited(retryAfter: error.retryAfterSeconds)
            noteServerReachable()
            PendingQueue.enqueue(body)
            return false
        } catch {
            NSLog("BigDaddy: heartbeat failed, queuing for retry: \(error.localizedDescription)")
            noteServerUnreachable()
            PendingQueue.enqueue(body)
            return false
        }
    }

    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?

    /// 用 NWPathMonitor 监听网络恢复：一旦从"不可达"变为"可达"，尝试补发积压的心跳。
    ///
    /// 注意这**不是**唯一的触发点，而只是最快的那个。"网络不畅"里最常见的几种场景恰好
    /// 不改变 path.status（酒店/学校的强制门户、DNS 黑洞、后端 5xx、被限流），此时 Wi-Fi
    /// 始终是 .satisfied，路径永远不翻转。所以补发还有另外两个触发点：每次实时心跳成功后
    /// （见 sendHeartbeat），以及 10 分钟一次的配置对账（见 AppDelegate）。
    func startNetworkMonitoring(onRecovery: @escaping @Sendable () -> Void) {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = path.status == .satisfied
            if satisfied && self.lastPathSatisfied == false {
                onRecovery()
            }
            self.lastPathSatisfied = satisfied
        }
        monitor.start(queue: DispatchQueue(label: "com.bigdaddy.pathmonitor"))
        pathMonitor = monitor
    }

    // MARK: - 限速补发

    private let backfillLock = NSLock()
    private var backfillRunning = false
    private var cancelHandlingRunning = false
    /// 服务端下发、等待执行的补传跳过水位线（Epoch 毫秒）。非空时慢速补发循环立即中断让路。
    private var requestedDiscardEpochMillis: Int64?
    private var timeReference: TrustedTimeReference?
    /// 被服务端限流后，不早于这个时刻再发补发请求。实时心跳撞到 429 时也会写这个值，
    /// 让补发一起退避——实时上报的优先级高于补发历史，不能让补发把当下的心跳挤掉。
    /// 记的是 systemUptime：退避只关心过了多久，中途校正时间不该把它拉长或缩短。
    private var rateLimitedUntil: TimeInterval?

    /// 两条补发之间的间隔。约合 15 次/分钟，与后端给每台设备的 60 次/分钟额度之间
    /// 刻意留出大片余量：同一分钟里还要容纳 1 次周期心跳和最多约 20 次 APP_SWITCH
    /// 即时上报（防抖窗口 2 秒）。宁可补得慢一点，也不要让补发把实时上报挤成 429。
    /// 真实节奏由服务端的 Retry-After 兜底校正，这个常量只是起步值。
    private let backfillInterval: TimeInterval = 4.0
    /// 同一条记录连续被限流这么多次就收手，把机会让给下一个触发点，避免在长时间限流下
    /// 空转（每次循环都要等一个退避窗口，虽不是忙等，但也没有继续下去的意义）。
    private let maxConsecutiveRateLimits = 5
    /// 跳过常规补传后，无延迟连续上报剩余 L1/L2 关键安全与电源记录的单批上限（远低于 60/min 限流）。
    private let maxImmediatePreservedFlush = 15

    /// 启动限速补发（幂等）：已经在补的时候直接返回，队列空时什么都不做。
    ///
    /// 之所以是"限速"而不是一股脑发完：后端按设备限流，一次长时间断网可能积压上千条，
    /// 全速灌进去只会让前几十条成功、其余全部 429——而 429 在客户端和网络故障走同一条
    /// 路径（重新入队），结果就是补发在最需要它的时候原地失效。
    /// 抢占"补发进行中"标记。拿到返回 true，已有补发在跑返回 false。
    ///
    /// 刻意做成同步方法而不是在 async 函数里直接持锁：NSLock 在异步上下文里加解锁
    /// 会跨越潜在的挂起点（Swift 6 里直接是错误），而这里加锁与解锁之间没有任何 await，
    /// 封成同步调用既正确又能消掉那条诊断。
    private func beginBackfill() -> Bool {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        if backfillRunning || cancelHandlingRunning || requestedDiscardEpochMillis != nil {
            return false
        }
        backfillRunning = true
        return true
    }

    private func endBackfill() {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        backfillRunning = false
    }

    private func isBackfillRunning() -> Bool {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        return backfillRunning
    }

    private func recordRequestedDiscard(_ cutoffMs: Int64) {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        if let current = requestedDiscardEpochMillis, current >= cutoffMs { return }
        requestedDiscardEpochMillis = cutoffMs
    }

    private func noteServerClock(_ serverEpochMillis: Int64?) {
        guard let serverEpochMillis,
              let reference = TrustedClock.reference(serverEpochMillis: serverEpochMillis) else { return }
        backfillLock.lock()
        let replaced = reference.supersedes(timeReference)
        if replaced { timeReference = reference }
        backfillLock.unlock()
        // 网站过滤按这个参照判定"现在"（见 TrustedTimeReference）。一次开机通常只换一次，
        // 换了才重写过滤配置。
        if replaced {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.webFilterConfigChangedNotification, object: self)
            }
        }
    }

    /// 最近一次测得的可信时间参照，网站过滤和菜单里的每周计划状态用它判定"现在"
    var trustedTimeReference: TrustedTimeReference? {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        return timeReference
    }

    /// 上报链路的"现在"：签名和事件时刻都用它，不用墙钟。系统时间一旦偏离真实时间
    /// 超过 5 分钟，服务端会拒掉所有签名请求——孩子拨一下系统时间就能断掉全部上报。
    /// 本次运行还没联上过服务端时只能先用墙钟，偏了的话由第一个 401 响应纠正（见 send）。
    var trustedNow: Date { TrustedClock.now(reference: trustedTimeReference) }

    private func clearRequestedDiscard(upTo cutoffMs: Int64) {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        if let current = requestedDiscardEpochMillis, current <= cutoffMs {
            requestedDiscardEpochMillis = nil
        }
    }

    private func hasPendingDiscardRequest() -> Bool {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        return requestedDiscardEpochMillis != nil
    }

    private func beginCancelHandling() -> Bool {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        if cancelHandlingRunning { return false }
        cancelHandlingRunning = true
        return true
    }

    private func endCancelHandling() {
        backfillLock.lock()
        defer { backfillLock.unlock() }
        cancelHandlingRunning = false
    }

    /// 把实时队列深度与预检摘要注入在途补发包，避免历史请求体里冻结的旧 pendingQueueDepth 污染服务端读数。
    private static func attachLiveQueueMetadata(to body: [String: Any], excludingEntryID: UInt64) -> [String: Any] {
        var outgoing = body
        let afterSummary = PendingQueue.summary(excludingEntryID: excludingEntryID)
        var meta = (outgoing["metadata"] as? [String: Any]) ?? [:]
        meta["livePendingQueueDepth"] = afterSummary?.totalCount ?? 0
        meta["livePendingQueueSummary"] = afterSummary?.toMetadataPayload() ?? NSNull()
        // 告诉服务端这是补发的历史记录而不是实时上报：服务端只对补发包套用跳过水位线，
        // 实时心跳无论本机时钟偏多少都不会被误丢。
        meta["backfilled"] = true
        outgoing["metadata"] = meta
        return outgoing
    }

    func startBackfillIfNeeded() async {
        // 有待处理的跳过请求时不补发，也不在这里清理：同 refreshConfig 那处，交给下一条心跳响应，
        // 它会先测好时钟偏差再处理。
        if let cutoffMs = config.backfillDiscardBeforeEpochMillis,
           BackfillCancelState.needsHandling(cutoffMs) {
            recordRequestedDiscard(cutoffMs)
            return
        }
        // 凭据失效时每一条都会被拒；恢复后第一次心跳成功会再触发补发
        guard !credentialsInvalid, beginBackfill() else { return }
        defer { endBackfill() }

        let depth = PendingQueue.depth
        guard depth > 0 else { return }
        NSLog("BigDaddy: starting paced backfill of \(depth) queued heartbeat(s)")
        await drainPendingQueue()
    }

    private func drainPendingQueue() async {
        var sent = 0
        var consecutiveRateLimits = 0

        while true {
            if Task.isCancelled || hasPendingDiscardRequest() { return }

            // 退避窗口内先睡够，再取队首——睡醒之后队列可能已经被实时心跳追加了新条目，
            // 但队首（最老的那条）不会变，取的顺序依然是从旧到新。
            if let until = rateLimitedUntil {
                let seconds = until - ProcessInfo.processInfo.systemUptime
                if seconds > 0, await sleepInterruptibly(seconds: seconds) { return }
            }

            if hasPendingDiscardRequest() { return }
            guard let peeked = PendingQueue.peekOldestEntry() else { break }
            let outgoingBody = Self.attachLiveQueueMetadata(to: peeked.body, excludingEntryID: peeked.id)

            do {
                let data = try await request(path: "/bigdaddy/client/heartbeat", method: "POST", body: outgoingBody, signed: true)
                var responseDiscardMs: Int64?
                if let response = try? JSONDecoder.bigDaddy.decode(ApiResponse<HeartbeatResponse>.self, from: data) {
                    if let pending = response.data.hasPendingCommand, pending {
                        config.hasPendingCommand = true
                    }
                    if let token = response.data.syncToken {
                        remoteSyncToken = token
                    }
                    noteServerClock(response.data.serverEpochMillis)
                    responseDiscardMs = response.data.backfillDiscardBeforeEpochMillis
                }
                guard PendingQueue.remove(id: peeked.id) else {
                    // 已经发送成功，但摘除没能落盘（磁盘满/权限问题）——磁盘上的队首
                    // 其实还是这一条。跟网络失败一视同仁，立刻退出：继续循环只会把
                    // 这条已经发过的记录当成"新的队首"再读到、每隔几秒重发一次，
                    // 没有自然终止条件。留给下一个触发点（网络路径变化/下次心跳成功/
                    // 60 秒兜底轮询）重试，那时磁盘问题可能已经恢复。
                    NSLog("BigDaddy: backfill interrupted, sent but could not persist removal (disk write failing?)")
                    return
                }
                sent += 1
                consecutiveRateLimits = 0
                if let cutoffMs = responseDiscardMs, BackfillCancelState.needsHandling(cutoffMs) {
                    recordRequestedDiscard(cutoffMs)
                    Task { await self.processBackfillDiscardIfNeeded(cutoffEpochMillis: cutoffMs) }
                    return
                }
            } catch let error as BigDaddyAPIError where error.isRateLimited {
                consecutiveRateLimits += 1
                noteRateLimited(retryAfter: error.retryAfterSeconds)
                if consecutiveRateLimits >= maxConsecutiveRateLimits {
                    NSLog("BigDaddy: backfill paused after \(consecutiveRateLimits) rate limits, \(PendingQueue.depth) left")
                    return
                }
                continue    // 不摘除队首，退避结束后重试同一条
            } catch let error as BigDaddyAPIError where error.isAuthFailure {
                // 凭据失效：整个补发都过不了验签，继续下去毫无意义
                NSLog("BigDaddy: backfill aborted, credentials rejected (401)")
                markCredentialsInvalid()
                return
            } catch let error as BigDaddyAPIError where (400..<500).contains(error.statusCode) {
                // 4xx（非 401/429）说明**这一条**的内容被服务端明确拒绝，重试多少次都一样。
                // 必须丢掉它，否则这条"毒丸"会永远卡在队首，把它后面所有正常记录一起堵死
                // （典型来源：旧版客户端写下的、字段已经不兼容的队列条目）。
                NSLog("BigDaddy: dropping unacceptable queued entry (HTTP \(error.statusCode)): \(error.errorDescription ?? "")")
                guard PendingQueue.remove(id: peeked.id) else {
                    // 同上：丢弃动作没能落盘，磁盘上这条"毒丸"还在队首。继续循环会
                    // 把它当队首重新读到，重复走一遍同样注定失败的请求——同样退避，
                    // 留给下一个触发点重试。
                    NSLog("BigDaddy: backfill interrupted, could not persist drop of poison entry (disk write failing?)")
                    return
                }
                continue
            } catch {
                // 网络又断了：队列原样保留，等下一个触发点
                NSLog("BigDaddy: backfill interrupted (\(error.localizedDescription)), \(PendingQueue.depth) left")
                return
            }

            if await sleepInterruptibly(seconds: backfillInterval) { return }
        }

        if sent > 0 {
            NSLog("BigDaddy: backfill complete, \(sent) heartbeat(s) delivered")
            AuditLog.record("BACKFILL_COMPLETED count=\(sent)")
        }
    }

    /// 分段睡眠以便在 250ms 内响应家长下发的跳过补传指令；被中断时返回 true。
    private func sleepInterruptibly(seconds: TimeInterval) async -> Bool {
        var remaining = seconds
        let step: TimeInterval = 0.25
        while remaining > 0 {
            if Task.isCancelled || hasPendingDiscardRequest() { return true }
            let slice = min(step, remaining)
            try? await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            remaining -= slice
        }
        return Task.isCancelled || hasPendingDiscardRequest()
    }

    /// 执行家长下发的跳过常规补传指令：
    /// 1. 等当前在途单条补发请求收尾；
    /// 2. 摘除水位线及之前的 L3 常规流水，保留 L1 安全异常与 L2 电源边界记录；
    /// 3. 无延迟连续上报完保留的关键记录（消除横幅从 N 条闪变到几条再消失的跳变）；
    /// 4. 向服务端回执统计摘要并写入 BACKFILL_CANCELLED 守护审计行。
    func processBackfillDiscardIfNeeded(cutoffEpochMillis: Int64) async {
        guard config.bound, !credentialsInvalid, BackfillCancelState.needsHandling(cutoffEpochMillis) else {
            clearRequestedDiscard(upTo: cutoffEpochMillis)
            return
        }
        recordRequestedDiscard(cutoffEpochMillis)
        guard beginCancelHandling() else { return }
        defer { endCancelHandling() }

        // 慢速补发循环看到 requestedDiscardEpochMillis 后，会在手上这条请求结束（成功、失败或超时）时退出。
        // 必须等它真正退出再动队列：在途那条若是保留记录，下面的急速排空会把同一条再发一次，
        // 服务端按心跳 id 去重拦不住，重复的 FORCE_KILL 会生成两条告警、发两封邮件。
        while isBackfillRunning() {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        guard BackfillCancelState.needsHandling(cutoffEpochMillis) else {
            clearRequestedDiscard(upTo: cutoffEpochMillis)
            return
        }

        // 上一次点击已经清理完、回执却没送达（断网），家长又点了一次：先把那一批的回执补上。
        // 否则下面为新水位线保存的回执会覆盖它，那一批跳过了多少条就再也报不上去了。
        // 服务端按回执自带的水位线确认，旧回执不会把这一次也标成已完成。
        if let staleCutoff = BackfillCancelState.pendingAckCutoff(), staleCutoff < cutoffEpochMillis {
            guard await sendBackfillCancelAck(cutoffEpochMillis: staleCutoff) else { return }
        }

        // 水位线是服务端时刻，队列里的 reportedAt 出自 trustedNow，两者同一条时间轴，直接可比
        let cutoffDate = Date(timeIntervalSince1970: Double(cutoffEpochMillis) / 1000)
        if BackfillCancelState.pendingAckPayload(for: cutoffEpochMillis) == nil {
            guard let result = PendingQueue.discardRoutineEntries(onOrBefore: cutoffDate) else {
                NSLog("BigDaddy: backfill cancel could not persist queue trim; will retry on next heartbeat")
                return
            }
            BackfillCancelState.savePendingAck(cutoffEpochMillis: cutoffEpochMillis, result: result)
            if result.droppedCount > 0 {
                NSLog("BigDaddy: skipped \(result.droppedCount) routine backfilled record(s), kept \(result.keptSecurityCount) security + \(result.keptPowerCount) power boundary record(s)")
                AuditLog.record("BACKFILL_CANCELLED dropped=\(result.droppedCount) keptSecurity=\(result.keptSecurityCount) keptPower=\(result.keptPowerCount)")
            }
        }

        // 无延迟优先发完保留下来的关键安全/开关机记录（通常仅数条）
        var flushed = 0
        while flushed < maxImmediatePreservedFlush, let peeked = PendingQueue.peekOldestEntry() {
            if let stamp = peeked.body["reportedAt"] as? String,
               let reportedAt = BigDaddyDateParser.parse(stamp),
               reportedAt > cutoffDate {
                // 已排到点击取消水位线之后产生的新记录，交给常规补发通道按限速节奏处理
                break
            }
            let outgoingBody = Self.attachLiveQueueMetadata(to: peeked.body, excludingEntryID: peeked.id)
            do {
                _ = try await request(path: "/bigdaddy/client/heartbeat", method: "POST", body: outgoingBody, signed: true, timeout: 10)
                guard PendingQueue.remove(id: peeked.id) else { break }
                flushed += 1
            } catch let error as BigDaddyAPIError where !error.isAuthFailure && !error.isRateLimited && (400..<500).contains(error.statusCode) {
                guard PendingQueue.remove(id: peeked.id) else { break }
                continue
            } catch {
                break
            }
        }

        guard await sendBackfillCancelAck(cutoffEpochMillis: cutoffEpochMillis) else { return }
        clearRequestedDiscard(upTo: cutoffEpochMillis)

        if PendingQueue.depth > 0 {
            Task { await self.startBackfillIfNeeded() }
        }
    }

    /// 把某条水位线已保存的清理统计回执给服务端；送达返回 true。没有保存的统计时也返回 false。
    private func sendBackfillCancelAck(cutoffEpochMillis: Int64) async -> Bool {
        guard var ackBody = BackfillCancelState.pendingAckPayload(for: cutoffEpochMillis) else { return false }
        ackBody["remainingDepth"] = PendingQueue.depth
        do {
            _ = try await request(path: "/bigdaddy/client/backfill/cancelled", method: "POST", body: ackBody, signed: true, timeout: 10)
            BackfillCancelState.markAcked(cutoffEpochMillis)
            return true
        } catch let error as BigDaddyAPIError where error.isAuthFailure {
            markCredentialsInvalid()
            return false
        } catch {
            NSLog("BigDaddy: backfill cancel ack failed, will retry: \(error.localizedDescription)")
            return false
        }
    }

    /// 记下限流退避截止时刻。服务端带了 Retry-After 就听它的，没带则保守退避一分钟
    /// （限流桶是整分钟一次性补满的，等满一分钟一定拿得到令牌）。
    private func noteRateLimited(retryAfter: Int?) {
        let seconds = TimeInterval(retryAfter ?? 60)
        let until = ProcessInfo.processInfo.systemUptime + seconds
        if let current = rateLimitedUntil, current > until { return }
        rateLimitedUntil = until
    }

    /// 正常退出（已通过远程验证码确认）：同步阻塞发送 SHUTDOWN 心跳，确保 HTTP 请求
    /// 在进程真正退出前已经从本机发出，再清除墓碑文件。此前用 Task.detached 异步发起
    /// 后立即返回，调用方紧接着 NSApp.terminate() 可能在请求真正发出前就把进程杀掉，
    /// 导致家长端收不到孩子正常退出的记录。这里用信号量把异步请求桥接成同步阻塞，
    /// 并设置较短的超时（默认 2.5 秒）防止网络异常时卡死退出流程——不强求等到服务端
    /// 响应，只保证请求已经发出或已经写入补发队列。
    /// 注意：全局只应在这一处（quitWithPassword 校验通过后）调用一次；
    /// applicationWillTerminate 不再重复调用，避免 SHUTDOWN 被重复上报两次。
    func sendShutdownSync(timeout: TimeInterval = 2.5) {
        sendEventSync(event: .shutdown, timeout: timeout)
        Self.retireRuntimeLock()
    }

    /// 同步阻塞发送一条事件，用于"进程/系统马上就要停下来，必须先把请求发出去"的场合
    /// （正常退出、系统休眠）。用信号量把异步请求桥接成同步，并设较短超时防止网络异常时
    /// 卡死调用方——不强求等到服务端响应，只保证请求已经发出或已经写入补发队列。
    ///
    /// 休眠场景尤其依赖这个同步语义：macOS 在 willSleep 通知里只给应用几秒钟，
    /// 异步发起后立刻返回的话，进程往往在请求真正上路之前就被冻结了。
    func sendEventSync(event: EventType, timeout: TimeInterval = 2.5) {
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            await self.sendHeartbeat(event: event)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeout)
    }

    /// 限时上报，用于信号处理场景：绝不无限等待网络，避免拖着进程迟迟无法退出。
    /// 返回是否确认送达（超时或请求失败都算未确认）。
    private func sendForceKillHeartbeatWithTimeout(seconds: UInt64 = 2) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.sendHeartbeat(event: .forceKill) }
            group.addTask {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// 收到 SIGTERM/SIGINT/SIGHUP 时调用：这些信号意味着进程被外部终止，而不是
    /// 孩子通过菜单走验证码确认的正常退出，因此上报事件类型是 FORCE_KILL 而不是
    /// SHUTDOWN，让家长知道守护进程是被意外/强制关闭的。只有确认上报成功才清除
    /// 墓碑文件；上报失败或超时（例如进程正被系统强制拖走）则保留墓碑，交给下次
    /// 启动时的兜底检测补报，避免这次事件被无声丢弃。
    static func sharedForceKillPing(completion: @escaping () -> Void) {
        guard let instance = lastSharedInstance else {
            completion()
            return
        }
        Task {
            let reported = await instance.sendForceKillHeartbeatWithTimeout()
            if reported {
                retireRuntimeLock()
            }
            completion()
        }
    }

    /// 每块显示器各存一份上次的缩略指纹。之前是单个 `lastImagePixels`，多屏下会互相
    /// 覆盖：主屏静止、副屏在放视频时，两屏轮流写同一个槽位，比较的永远是"这块屏 vs
    /// 另一块屏"，diff 恒定很大，去重彻底失效（反过来两屏内容相近时又会互相压制）。
    /// 按 displayID 分桶后，每块屏只和自己的上一帧比。
    private var lastImagePixelsByDisplay: [CGDirectDisplayID: [UInt8]] = [:]

    /// 显示器被拔掉后，它那份指纹就成了永远不会再被比较、也不会再被覆盖的死数据。
    /// 每轮截图后按当前在线的显示器裁剪一次——同一个 displayID 被系统回收再分配给
    /// 另一块屏时，也不会拿旧屏的指纹去和新屏比。
    private func pruneStaleDisplayFingerprints(keeping liveIDs: Set<CGDirectDisplayID>) {
        lastImagePixelsByDisplay = lastImagePixelsByDisplay.filter { liveIDs.contains($0.key) }
    }

    func isImageSimilarToLast(cgImage: CGImage, displayID: CGDirectDisplayID) -> Bool {
        let width = 8
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return false
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        
        guard let lastPixels = lastImagePixelsByDisplay[displayID] else {
            lastImagePixelsByDisplay[displayID] = pixels
            return false
        }
        lastImagePixelsByDisplay[displayID] = pixels
        
        var diffSum: Int = 0
        for i in 0..<pixels.count {
            diffSum += abs(Int(pixels[i]) - Int(lastPixels[i]))
        }
        let averageDiff = Double(diffSum) / Double(pixels.count)
        NSLog("BigDaddy: Screenshot similarity diff score = \(averageDiff) (display \(displayID))")
        return averageDiff < 8.0
    }

    /// 16×16 分块的"任一块变化即算变化"判定，AI 模式下取代上面那个全局平均版本。
    ///
    /// 为什么不能沿用 8×8 全局平均：一个占屏幕 1/16 面积的画中画，在 8×8 缩略图上只落在
    /// 1~2 个像素上，平均 diff 被其余 62 个静止像素稀释到远低于阈值——**恰恰是 AI 模式
    /// 最想抓的"角落里偷偷放视频"，会被第一关无声滤掉**。漏斗和目标是矛盾的。
    /// 改成分块后，只要有任何一小块区域在动，整屏就算变化。
    ///
    /// 阈值取 18 而不是全局版的 8：单块面积小、噪声占比更高，沿用 8 会被 JPEG 抖动、
    /// 鼠标指针、闪烁的光标误触发，那样等于去重彻底失效、每一轮都上传。
    ///
    /// 与全局版共用 `lastImagePixelsByDisplay` 是**故意不做**的：两者的采样尺寸不同
    /// （8×8 vs 16×16），共用一个槽位会在家长切换推送模式的那一轮拿 64 个字节去比
    /// 256 个字节。各自分桶，切换模式时最多多传一轮。
    private var lastBlockPixelsByDisplay: [CGDirectDisplayID: [UInt8]] = [:]

    func isImageSimilarToLastBlockwise(cgImage: CGImage, displayID: CGDirectDisplayID) -> Bool {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return false
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        guard let lastPixels = lastBlockPixelsByDisplay[displayID], lastPixels.count == pixels.count else {
            lastBlockPixelsByDisplay[displayID] = pixels
            return false
        }
        lastBlockPixelsByDisplay[displayID] = pixels

        // 任一块超阈值即判为"有变化"。用最大值而不是平均值，正是全局版那个毛病的解药。
        var maxDiff = 0
        for i in 0..<pixels.count {
            maxDiff = max(maxDiff, abs(Int(pixels[i]) - Int(lastPixels[i])))
        }
        NSLog("BigDaddy: Screenshot blockwise max diff = \(maxDiff) (display \(displayID))")
        return maxDiff < 18
    }

    /// 上传失败后清掉这几块屏的画面记录。两个相似判断一比较就记下新画面，而这一轮家长并没有
    /// 收到；不清掉的话，画面没再变化时下一轮会被当成"和上次一样"跳过，这张图就再也不会补传。
    func forgetLastImages(displayIDs: [CGDirectDisplayID]) {
        for displayID in displayIDs {
            lastImagePixelsByDisplay[displayID] = nil
            lastBlockPixelsByDisplay[displayID] = nil
        }
    }

    /// 获取当前前台应用名称。
    static func currentActiveAppName() -> String {
        guard let front = NSWorkspace.shared.frontmostApplication else { return "" }
        return front.localizedName ?? ""
    }

    /// 获取当前前台应用的 Bundle ID。若是 loginwindow 则返回 nil。
    static func currentActiveBundleId(aiMode: Bool) -> String? {
        guard aiMode, let front = NSWorkspace.shared.frontmostApplication else { return nil }
        if front.bundleIdentifier == "com.apple.loginwindow" || front.localizedName == "loginwindow" {
            return nil
        }
        return front.bundleIdentifier
    }

    /// 当前运行中、有 Dock 图标的**非前台**应用名（localizedName）。
    ///
    /// 服务端的「重点关注名单」承诺的是"前台**或后台**出现即深度盘查"，而
    /// "前台挂着作业文档、后台开着 B 站"恰恰是这条规则最主要的场景——只上报前台应用的话，
    /// 这一半承诺一次也兑现不了。
    ///
    /// 只取 `.regular` 激活策略的应用：`.accessory` / `.prohibited` 是菜单栏小工具和
    /// 后台守护进程（包括本程序自己），它们对"孩子在干什么"没有任何信息量，
    /// 全量上报只会让这个列表长到不可读，也是不必要的信息外泄。
    ///
    /// 名字里出现的逗号会被替换掉：这个列表以逗号拼进 query string，
    /// 应用名里带逗号会把一条拆成两条，服务端匹配到的就是半截名字。
    static func backgroundAppNames() -> [String] {
        let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != frontmostPid }
            .compactMap { $0.localizedName }
            .map { $0.replacingOccurrences(of: ",", with: " ") }
            // 去重后截断：多显示器 + 多用户会话下这个列表可能意外地长，而 query string
            // 有长度上限，撑爆了整次上传都会失败——宁可少报几个后台应用。
            .reduce(into: [String]()) { acc, name in if !acc.contains(name) { acc.append(name) } }
            .prefix(30)
            .map { $0 }
    }

    /// 系统当前是否有 App 在输出音频。
    ///
    /// "在看视频"与"在出声"高度相关，而这是个纯元数据信号：零 token、毫秒级、不需要
    /// 任何额外权限。它单独不足以定性（会议软件也出声），但作为交叉证据非常强——
    /// 前台是代码编辑器、画面看着在写作业、系统却在放声音，这三条凑一起就很说明问题。
    ///
    /// **判不出时返回 nil，绝不用 false 冒充"确定没有"**：服务端会把 nil 渲染成"未知"，
    /// 而一个假的"静音"会让模型据此排除掉一个其实成立的可能。
    func systemAudioActive() -> Bool? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
            deviceID != kAudioObjectUnknown else {
            return nil
        }

        var running = UInt32(0)
        var runningSize = UInt32(MemoryLayout<UInt32>.size)
        var runningAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            deviceID, &runningAddress, 0, nil, &runningSize, &running) == noErr else {
            return nil
        }
        return running != 0
    }

    /// 是否有进程持有"阻止显示器休眠"的电源断言，以及（尽力而为的）持有者名字。
    ///
    /// 视频播放器、游戏、正在播放的浏览器标签页几乎都会持有
    /// `PreventUserIdleDisplaySleep`，这是"有东西在全速播放/运行"的强指示。同样零成本。
    ///
    /// 注意会议软件、演示软件也持有它——所以它是给模型的一条证据，不是判据。
    /// 取不到时返回 nil（上报"未知"），同上：不用 false 冒充确定。
    func displaySleepAssertion() -> (prevented: Bool, owner: String?)? {
        var status: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
              let dict = status?.takeRetainedValue() as? [String: Int] else {
            return nil
        }
        let level = dict[kIOPMAssertionTypePreventUserIdleDisplaySleep as String] ?? 0
        guard level > 0 else {
            return (false, nil)
        }
        return (true, displaySleepAssertionOwner())
    }

    /// 尽力找出持有断言的进程名。拿不到就返回 nil——**没有名字不该让"有人在阻止息屏"
    /// 这个已经确定的事实也一起丢掉**，所以它和上面那个函数是分开的两步。
    private func displaySleepAssertionOwner() -> String? {
        // IOPMCopyAssertionsByProcess 的出参是 CFDictionary（键是 pid 的 CFNumber），
        // 不是 CFArray——签名里那个 "Array" 指的是每个 pid 对应的断言列表。
        var byProcess: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
              let entries = byProcess?.takeRetainedValue() as? [Int: [[String: Any]]] else {
            return nil
        }
        let target = kIOPMAssertionTypePreventUserIdleDisplaySleep as String
        for (pid, assertions) in entries {
            for assertion in assertions {
                let type = assertion[kIOPMAssertionTypeKey as String] as? String
                let held = assertion[target] != nil
                guard type == target || held else { continue }
                if let name = NSRunningApplication(processIdentifier: pid_t(pid))?.localizedName {
                    return name
                }
            }
        }
        return nil
    }

    // 受支持的浏览器按 **bundle identifier** 匹配，不再按 localizedName 做子串匹配：
    // 应用名会随系统语言变化（中文系统下 Safari 的 localizedName 是"Safari浏览器"）、
    // 会被用户改名，而且子串匹配本身就脆——"Google Chrome" 会抢先命中
    // "Google Chrome Canary"，"Arc" 会命中 "Archive Utility"，都得靠排序和特例去绕。
    // bundle id 是稳定且唯一的，一次匹配到底。
    //
    // 注意：AppleScript 自动化是按"发起方 App × 目标 App"逐对授权的 TCC 权限
    // （kTCCServiceAppleEvents），与辅助功能、屏幕录制完全独立，且需要 Info.plist 里的
    // NSAppleEventsUsageDescription 才能弹出授权框，否则静默失败。
    enum BrowserDialect {
        /// Chromium 系：`title`/`URL` of active tab
        case chromium
        /// Safari 系：`name`/`URL` of current tab
        case safari
    }

    static let supportedBrowsers: [String: BrowserDialect] = [
        "com.google.Chrome": .chromium,
        "com.google.Chrome.canary": .chromium,
        "com.google.Chrome.beta": .chromium,
        "com.google.Chrome.dev": .chromium,
        "org.chromium.Chromium": .chromium,
        "com.microsoft.edgemac": .chromium,
        "com.microsoft.edgemac.Beta": .chromium,
        "com.brave.Browser": .chromium,
        "com.brave.Browser.beta": .chromium,
        "com.vivaldi.Vivaldi": .chromium,
        "com.operasoftware.Opera": .chromium,
        "company.thebrowser.Browser": .chromium,   // Arc
        "company.thebrowser.dia": .chromium,       // Dia
        "com.apple.Safari": .safari,
        "com.apple.SafariTechnologyPreview": .safari
    ]

    /// 前台是浏览器却拿不到 URL 时，究竟卡在哪一步。之前这些情况全部收敛成同一个空
    /// 字符串，客户端、后端、家长三方都无从判断"这台设备为什么没有网址记录"——
    /// 是权限没给（需要引导授权），还是浏览器压根没开窗口（正常，不该打扰用户），
    /// 又或者用的是 Firefox（能力边界，永远拿不到）。原因码随心跳上报，家长端据此提示。
    enum UrlUnavailableReason: String {
        /// 前台不是浏览器，本来就没有 URL 可言
        case notApplicable = "NOT_APPLICABLE"
        /// Firefox 等没有 AppleScript URL 接口的浏览器，且辅助功能这条路也没读出地址栏
        case unsupportedBrowser = "UNSUPPORTED_BROWSER"
        /// Firefox 系浏览器的地址栏只能走辅助功能读，而本机还没给辅助功能授权。
        /// 与 unsupportedBrowser 必须分开：那个是"这辈子都拿不到，别催了"，这个是
        /// "去系统设置勾一下就有了"，家长看到的提示完全不同。
        case accessibilityDenied = "ACCESSIBILITY_DENIED"
        /// 自动化权限被拒（-1743），需要引导家长去系统设置打开
        case notPermitted = "NOT_PERMITTED"
        /// 还没弹过授权框（-1744），可以主动触发一次系统授权
        case notDetermined = "NOT_DETERMINED"
        /// 浏览器在跑但没有可脚本窗口（-1719 / count 为 0），属正常状态
        case noWindow = "NO_WINDOW"
        /// 其他脚本错误，具体错误码见 NSLog
        case scriptFailed = "SCRIPT_FAILED"
    }

    /// 自动化权限的三态。用 AEDeterminePermissionToAutomateTarget 查询，
    /// askUserIfNeeded 为 false 时**不弹窗、不打扰**，可以每次心跳顺手查一次。
    /// 这是唯一能在进程内确定 BigDaddy 自己（而非 Terminal）授权状态的途径——
    /// TCC 按发起进程的代码签名身份记账，命令行里怎么试都测不到本 App 的状态。
    enum AutomationPermission: Equatable {
        case granted
        /// 用户点过"不允许"，之后不会再弹窗，只能去系统设置手动打开
        case denied
        /// 还没问过，可以弹一次系统授权框
        case notDetermined
        /// 目标浏览器没在运行，本次无法判定
        case targetNotRunning
        case unknown(OSStatus)
    }

    /// errAEEventWouldRequireUserConsent，部分 SDK 版本没有导出这个常量，用字面量兜底
    private static let errAEEventWouldRequireUserConsentCode: OSStatus = -1744

    /// 查询本进程对指定 bundle id 的自动化授权状态。
    /// - Parameter promptIfNeeded: true 时在"尚未询问"状态下会**同步阻塞并弹出**系统
    ///   授权框，因此只能在后台线程调用，且必须由明确的引导流程触发，不能挂在心跳上。
    static func automationPermission(forBundleID bundleID: String, promptIfNeeded: Bool) -> AutomationPermission {
        var target = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        // AECreateDesc 返回的是 OSErr(Int16)，AEDeterminePermissionToAutomateTarget 返回
        // 的是 OSStatus(Int32)，统一成后者再对外暴露
        let createStatus = OSStatus(AECreateDesc(typeApplicationBundleID, bytes, bytes.count, &target))
        guard createStatus == noErr else { return .unknown(createStatus) }
        defer { AEDisposeDesc(&target) }

        let status = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, promptIfNeeded)
        switch status {
        case noErr:
            return .granted
        case OSStatus(errAEEventNotPermitted):
            return .denied
        case errAEEventWouldRequireUserConsentCode:
            return .notDetermined
        case OSStatus(procNotFound):
            return .targetNotRunning
        default:
            return .unknown(status)
        }
    }

    /// 标题和 URL 在同一个 AppleScript 往返里一起拿，中间用这个几乎不可能出现在真实
    /// 标题/URL 里的不可见字符拼接，回来后再拆开——避免对同一个浏览器发两次独立的
    /// Apple Event（各自都是一次完整的 tell-application 往返）。
    private static let browserFieldSeparator = "\u{2063}"

    /// 生成向指定浏览器一次性查询"当前标签页标题 + URL"的 AppleScript。
    ///
    /// 脚本自带 try/on error 分支并返回 "OK"/"ERR" 前缀的结构化结果：浏览器侧的错误
    /// （典型的是 -1719 没有窗口）必须能和"权限被拒"区分开。
    ///
    /// 关键：权限类错误（-1743/-1744）**两条路都可能走**——脚本里的 try 会捕获它们并
    /// 变成一个"成功"的 ERR 字符串结果，逃不掉的那部分才落进 NSAppleScript 错误字典的
    /// NSAppleScriptErrorNumber。所以调用方必须两层都解析，少一层就会把"被系统回绝"
    /// 误读成"已授权"（probeAutomation 早先就栽在这里，见其注释）。
    ///
    /// 用 `application id` 而不是应用名，与 supportedBrowsers 的匹配键保持一致。
    private func browserTabCombinedScript(bundleID: String, dialect: BrowserDialect) -> String {
        let sep = BigDaddyClient.browserFieldSeparator
        let tabExpr = dialect == .chromium
            ? (title: "title of active tab of front window", url: "URL of active tab of front window")
            : (title: "name of current tab of front window", url: "URL of current tab of front window")
        return """
        tell application id "\(bundleID)"
            try
                if (count of windows) is 0 then return "ERR\(sep)NO_WINDOW"
                return "OK\(sep)" & (\(tabExpr.title)) & "\(sep)" & (\(tabExpr.url))
            on error errMsg number errNum
                return "ERR\(sep)" & errNum
            end try
        end tell
        """
    }

    /// 执行 AppleScript，成功返回字符串结果，失败返回 NSAppleScript 报的错误码。
    /// 之前这里把错误整个吞掉、一律返回 ""，导致权限被拒和"浏览器没开窗口"在上层
    /// 完全无法区分，也没有任何日志——这正是"有的设备有链接、有的没有"查不下去的原因。
    /// OSStatus 是 Int32，不符合 Error，用不了 Result；这里用一个专门的两态枚举
    enum AppleScriptOutcome {
        case success(String)
        case failure(OSStatus)
    }

    private func runAppleScript(_ source: String) -> AppleScriptOutcome {
        guard let script = NSAppleScript(source: source) else { return .failure(OSStatus(errOSAScriptError)) }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            let code = (error[NSAppleScript.errorNumber] as? NSNumber)?.int32Value ?? OSStatus(errOSAScriptError)
            return .failure(code)
        }
        return .success(result.stringValue ?? "")
    }

    /// AppleScript 层面的错误码 → 原因码。
    private func reason(forScriptError code: OSStatus) -> UrlUnavailableReason {
        switch code {
        case OSStatus(errAEEventNotPermitted):
            return .notPermitted
        case BigDaddyClient.errAEEventWouldRequireUserConsentCode:
            return .notDetermined
        case OSStatus(errAEIllegalIndex), OSStatus(errAENoSuchObject):
            return .noWindow
        default:
            return .scriptFailed
        }
    }

    /// AppleScript 层面的错误码 → 自动化授权状态。
    ///
    /// 与上面的 reason(forScriptError:) 是同一批错误码的两种读法，故意分开：心跳关心的是
    /// "这条记录为什么没有链接"，授权引导关心的是"用户还需不需要做什么"，同一个 -1719
    /// 在前者是"没有窗口"、在后者却是**权限正常**的证据（事件能被浏览器亲自回绝，说明它
    /// 已经送达了）。合并成一个枚举只会逼调用方在两种语义之间来回翻译。
    private func permission(forScriptError code: OSStatus) -> AutomationPermission {
        switch code {
        case OSStatus(errAEEventNotPermitted):
            return .denied
        case BigDaddyClient.errAEEventWouldRequireUserConsentCode:
            return .notDetermined
        case OSStatus(errAEIllegalIndex), OSStatus(errAENoSuchObject):
            // 浏览器亲自回的错 → 事件送达了 → 权限没问题
            return .granted
        case OSStatus(procNotFound):
            return .targetNotRunning
        default:
            return .unknown(code)
        }
    }

    /// 一次浏览器脚本往返的归一化结果。
    ///
    /// 存在的意义是把"错误码从哪一层冒出来"这件事在这里一次性抹平：脚本里的 try 会把
    /// 权限错误捕获成一个**成功返回**的 ERR 字符串，逃得掉的那部分才落进 NSAppleScript
    /// 的错误字典。两处调用方（心跳取 URL、引导查权限）都必须同时处理这两层，各写一遍
    /// 就必然有一处写漏——此前 probeAutomationByRealEvent 只看 NSAppleScript 那一层，
    /// 一见 .success 就判 granted，于是把"被系统回绝"的 ERR␣-1743 当成了授权成功，
    /// 对着一台完全没有权限的机器弹出"网址记录已生效"。
    private enum BrowserQueryOutcome {
        case tab(title: String, url: String)
        /// 浏览器在跑但没有可脚本窗口，或当前标签页尚未导航到任何地址
        case noWindow
        /// 归一化后的错误码，无论它来自脚本内的 on error 还是 NSAppleScript 错误字典
        case error(OSStatus)
        /// 脚本返回了预期之外的内容
        case malformed(String)
    }

    private func queryBrowserTab(bundleID: String, dialect: BrowserDialect) -> BrowserQueryOutcome {
        let script = browserTabCombinedScript(bundleID: bundleID, dialect: dialect)
        switch runAppleScript(script) {
        case .failure(let code):
            return .error(code)
        case .success(let raw):
            let parts = raw.components(separatedBy: BigDaddyClient.browserFieldSeparator)
            if parts.first == "OK", parts.count == 3 {
                // 极少数情况下浏览器会回一个空 URL（如刚打开、尚未导航的标签页），
                // 这不算失败，但也没有链接可展示，按"没有窗口内容"归类。
                guard !parts[2].isEmpty else { return .noWindow }
                return .tab(title: parts[1], url: parts[2])
            }
            if parts.first == "ERR", parts.count == 2 {
                if parts[1] == "NO_WINDOW" { return .noWindow }
                return .error(OSStatus(parts[1]) ?? OSStatus(errOSAScriptError))
            }
            return .malformed(raw)
        }
    }

    /// 浏览器场景下的标题 + URL，一次 AppleScript 往返拿全。
    /// 拿不到时返回具体原因，交由调用方回退到 CGWindowList/Accessibility（那两条路只有
    /// 标题，没有 URL），并把原因随心跳上报。
    private func browserTabInfo(bundleID: String, dialect: BrowserDialect)
        -> (info: (title: String, url: String)?, reason: UrlUnavailableReason?) {
        switch queryBrowserTab(bundleID: bundleID, dialect: dialect) {
        case .tab(let title, let url):
            return ((title: title, url: url), nil)
        case .noWindow:
            return (nil, .noWindow)
        case .error(let code):
            let reason = reason(forScriptError: code)
            NSLog("BigDaddy: browser query to \(bundleID) failed, OSStatus=\(code), reason=\(reason.rawValue)")
            return (nil, reason)
        case .malformed(let raw):
            NSLog("BigDaddy: unexpected AppleScript payload from \(bundleID): \(raw.prefix(120))")
            return (nil, .scriptFailed)
        }
    }

    /// 一次授权探测的结果：状态 + 顺带读到的当前网址。
    ///
    /// 带上 url 是为了让引导流程能拿**事实**而不是断言去回复用户——"现在读到的是
    /// https://…" 比"网址记录已生效"强得多，而且顺手堵死了误判：读不出真实网址就不
    /// 允许宣称成功。url 为 nil 只说明这一刻没有可读的地址（浏览器没开窗口等），
    /// 不代表权限有问题，两者由 permission 分别表达。
    struct AutomationProbe {
        let permission: AutomationPermission
        let url: String?
    }

    /// 用**真实的 Apple Event** 探测某个浏览器的自动化授权状态。
    ///
    /// 为什么不只用 AEDeterminePermissionToAutomateTarget：那个 API 传 typeWildCard 时
    /// 系统拿不到具体事件类别，实测存在"不弹询问、直接回否定结果"的情况——于是既没有
    /// 创建 TCC 记录（系统设置的自动化面板里因此看不到 BigDaddy），又让调用方误以为
    /// 用户拒绝过。而真正能可靠让系统弹出询问、并在 TCC 里落下记录的，就是老老实实发
    /// 一个真实事件（正是每次心跳在做的事）。
    ///
    /// 注意 notDetermined 状态下本调用会**同步阻塞到用户点选为止**（系统授权框），
    /// 因此只能在后台线程调用。
    func probeAutomation(bundleID: String) -> AutomationProbe {
        guard let dialect = BigDaddyClient.supportedBrowsers[bundleID] else {
            return AutomationProbe(permission: .unknown(OSStatus(errOSAScriptError)), url: nil)
        }
        switch queryBrowserTab(bundleID: bundleID, dialect: dialect) {
        case .tab(_, let url):
            return AutomationProbe(permission: .granted, url: url)
        case .noWindow:
            // 事件送达了浏览器、只是这一刻没有地址可读 → 权限是通的
            return AutomationProbe(permission: .granted, url: nil)
        case .error(let code):
            let permission = permission(forScriptError: code)
            if case .unknown = permission {
                NSLog("BigDaddy: automation probe to \(bundleID) got OSStatus=\(code)")
            }
            return AutomationProbe(permission: permission, url: nil)
        case .malformed(let raw):
            NSLog("BigDaddy: unexpected probe payload from \(bundleID): \(raw.prefix(120))")
            return AutomationProbe(permission: .unknown(OSStatus(errOSAScriptError)), url: nil)
        }
    }

    /// 本机已安装、且 BigDaddy 能读出网址的浏览器（bundle id）。
    ///
    /// 正在运行的排在前面：授权引导只对运行中的浏览器有意义（自动化授权框需要目标 App
    /// 在跑），而"已安装但没在跑"的仍要出现在自检清单里——孩子下次打开它就会用到，
    /// 家长在绑定那一刻把四个浏览器一次性看全，好过日后被四次零散提醒逐个打断。
    static func installedSupportedBrowsers() -> [String] {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return supportedBrowsers.keys
            .filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
            .sorted { lhs, rhs in
                let lRunning = running.contains(lhs), rRunning = running.contains(rhs)
                // 运行中的优先；同组内按 bundle id 排序，保证每次渲染的顺序稳定
                // （supportedBrowsers 是字典，keys 的遍历顺序本身没有保证）。
                return lRunning == rRunning ? lhs < rhs : lRunning
            }
    }

    /// 给"只能拿标题"的浏览器发一次真实的标题查询，把系统的自动化授权询问问出来。
    ///
    /// 不能复用 probeAutomation：那个函数第一步就要在 supportedBrowsers 里查方言，
    /// Firefox 查不到、直接返回 .unknown，调用方会把它当成"被拒"记进
    /// automationDeniedBundleIDs，于是菜单里冒出一条针对 Firefox 的「浏览器网址未授权」——
    /// 一个 Firefox 永远不可能满足的诉求。
    ///
    /// 与 probeAutomation 一样会**同步阻塞到用户点选为止**，只能在后台线程调用。
    func warmTitleAutomation(bundleID: String) {
        _ = runAppleScript(windowNameScript(bundleID: bundleID))
    }

    /// 已安装的"只能拿标题、拿不到网址"的浏览器（Firefox 系）。
    ///
    /// 与 installedSupportedBrowsers 分开是刻意的：那个列表驱动着菜单里的
    /// 「⚠️ 浏览器网址未授权 · 点此修复」和授权自检面板，都在谈**网址**读取；
    /// 把 Firefox 混进去，等于让家长对着一个根本不存在的网址开关反复折腾。
    /// 这个列表只有一个用途——绑定时顺带把自动化授权问出来，好让窗口标题这条路
    /// 从孩子第一次打开 Firefox 起就是通的。
    static func installedTitleOnlyBrowsers() -> [String] {
        knownUnscriptableBrowsers
            .filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
            .sorted()
    }

    /// 已经记过一笔的前台应用 bundle id，避免每次心跳都刷同一行日志
    private var loggedUnsupportedBundleIDs: Set<String> = []

    /// 前台应用没有命中 supportedBrowsers 时记一行（每个 bundle id 只记一次）。
    ///
    /// 为什么非记不可：其余所有诊断日志都写在 browserTabInfo 内部，而那个函数**只有
    /// 命中白名单才会被调用**。于是"浏览器没被识别"这种情况下一行日志都不会有，排查时
    /// 看到的是一片空白，和"客户端没在跑""日志没落盘"完全无法区分——实测就因此绕了一圈。
    /// 记下 bundle id 之后，往白名单里补一行就能解决的问题不必再猜。
    private func logUnsupportedFrontAppOnce(bundleID: String, appName: String?, known: Bool) {
        guard !bundleID.isEmpty, !loggedUnsupportedBundleIDs.contains(bundleID) else { return }
        loggedUnsupportedBundleIDs.insert(bundleID)
        NSLog("BigDaddy: front app not URL-capable, bundleID=\(bundleID), name=\(appName ?? "?"), knownBrowser=\(known)")
    }

    /// 最近一次取活动窗口时，浏览器 URL 为什么没拿到。随心跳上报给后端，
    /// 家长端据此把"没有链接"从一个哑状态变成一句可行动的提示。
    private(set) var lastUrlUnavailableReason: UrlUnavailableReason = .notApplicable
    /// 最近一次遇到的浏览器 bundle id，配合上面的原因码定位是哪个浏览器没授权
    private(set) var lastBrowserBundleID: String?

    /// 一次心跳/截图需要的"活动窗口标题 + 浏览器 URL"。浏览器优先走上面的合并 AppleScript
    /// 查询：下面的 CGWindowList(kCGWindowName) 与 Accessibility 两条路都需要屏幕录制或
    /// 辅助功能授权，dev 构建签名不稳定时经常两者都拿不到，导致标题恒为空；而 AppleScript
    /// 自动化是另一套按目标应用逐个授权的 TCC 权限，用它能在缺屏幕录制权限时仍抓到主流
    /// 浏览器的当前页面标题（顺带把 URL 也拿到，不需要再发一次 Apple Event）。
    func activeWindowInfo() -> (title: String, url: String) {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            lastUrlUnavailableReason = .notApplicable
            lastBrowserBundleID = nil
            return ("", "")
        }
        let bundleID = frontApp.bundleIdentifier ?? ""

        if let dialect = BigDaddyClient.supportedBrowsers[bundleID] {
            lastBrowserBundleID = bundleID
            let (info, reason) = browserTabInfo(bundleID: bundleID, dialect: dialect)
            if let info {
                lastUrlUnavailableReason = .notApplicable
                return info
            }
            lastUrlUnavailableReason = reason ?? .scriptFailed
            // 权限类失败广播出去，由 AppDelegate 决定要不要引导用户（带节流）
            if lastUrlUnavailableReason == .notPermitted || lastUrlUnavailableReason == .notDetermined {
                NotificationCenter.default.post(
                    name: BigDaddyClient.browserAutomationBlockedNotification,
                    object: nil,
                    userInfo: ["bundleID": bundleID, "reason": lastUrlUnavailableReason.rawValue]
                )
            }
        } else if BigDaddyClient.knownUnscriptableBrowsers.contains(bundleID) {
            lastBrowserBundleID = bundleID
            // 标题优先走 AppleScript 的**标准套件**（`name of front window`）。
            //
            // Firefox 没有浏览器套件（拿不到标签页 URL），但它的 Info.plist 里
            // NSAppleScriptEnabled 是 true，窗口的 name 属性照常可读——而窗口标题本身
            // 就是"页面标题 — Mozilla Firefox"，家长要的那半句信息全在里面。
            //
            // 这一步很关键：此前 Firefox 的标题只能走 CGWindowList(kCGWindowName) 或
            // 辅助功能，两条路各自要屏幕录制/辅助功能授权，两者都缺时家长端看到的是
            // 一条**既没有标题也没有链接**的空记录——换个浏览器就整条记录消失，看起来
            // 像客户端坏了。AppleScript 用的是另一套（且已经为 Chrome/Safari 引导过的）
            // 自动化授权，缺屏幕录制时也照样拿得到。
            let title = windowTitle(pid: frontApp.processIdentifier, bundleID: bundleID)
            // 地址栏只能从辅助功能树里读（见 addressBarURLViaAccessibility 的注释）。
            if let url = addressBarURLViaAccessibility(pid: frontApp.processIdentifier) {
                lastUrlUnavailableReason = .notApplicable
                return (title, url)
            }
            // 没读到地址栏时要分清是"缺授权"还是"这浏览器就这样"，家长能做的事不同。
            lastUrlUnavailableReason = AXIsProcessTrusted() ? .unsupportedBrowser : .accessibilityDenied
            logUnsupportedFrontAppOnce(bundleID: bundleID, appName: frontApp.localizedName, known: true)
            return (title, "")
        } else {
            lastBrowserBundleID = nil
            lastUrlUnavailableReason = .notApplicable
            logUnsupportedFrontAppOnce(bundleID: bundleID, appName: frontApp.localizedName, known: false)
        }

        return (windowTitle(pid: frontApp.processIdentifier), "")
    }

    /// 前台窗口标题。三条路依次尝试，因为它们各自依赖一套**互不相干**的授权：
    /// 1. `bundleID` 非空时先走 AppleScript 的标准套件（`name of front window`）——
    ///    依赖自动化授权，这是 Firefox 唯一还站得住的那条路（见 activeWindowInfo 里
    ///    knownUnscriptableBrowsers 分支的注释）；
    /// 2. CGWindowList 的 kCGWindowName——该字段自 macOS 10.15 起仅对持有**屏幕录制**
    ///    权限的进程返回，未授权时恒为空；
    /// 3. Accessibility 的 AXTitle——依赖**辅助功能**授权。
    private func windowTitle(pid: pid_t, bundleID: String? = nil) -> String {
        if let bundleID, case let .success(raw) = runAppleScript(windowNameScript(bundleID: bundleID)) {
            let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
        }
        let options = CGWindowListOption(arrayLiteral: .excludeDesktopElements, .optionOnScreenOnly)
        if let windowListInfo = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
            for info in windowListInfo {
                if let windowOwnerPID = info[kCGWindowOwnerPID as String] as? Int, windowOwnerPID == pid,
                   let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                   let title = info[kCGWindowName as String] as? String, !title.isEmpty {
                    return title
                }
            }
        }
        return accessibilityWindowTitle(pid: pid)
    }

    /// 只问窗口标题的 AppleScript。用**标准套件**的 `name of front window`，任何
    /// NSAppleScriptEnabled 的应用都答得上来，不需要浏览器套件——这正是它对 Firefox
    /// 有效而 browserTabCombinedScript 无效的原因。
    ///
    /// 出错分支返回空串而不是错误码：调用方只需要"拿没拿到标题"，拿不到自会往下走
    /// CGWindowList / 辅助功能两条兜底路；把权限码往上传在这里没有任何消费者。
    private func windowNameScript(bundleID: String) -> String {
        """
        tell application id "\(bundleID)"
            try
                if (count of windows) is 0 then return ""
                return name of front window
            on error
                return ""
            end try
        end tell
        """
    }

    /// Firefox 内部给地址栏输入框的元素 id。与界面语言无关（AXDescription 那一路是
    /// 本地化的，中文版 Firefox 上是"使用 Google 搜索，或者输入网址"，拿它做匹配换个
    /// 语言就失效），实测在 Firefox 上稳定返回 "urlbar-input"。
    private static let firefoxURLBarDOMIdentifier = "urlbar-input"

    /// 网页内容区在辅助功能树里的角色。地址栏一定不在它里面，而它下面挂的是整棵 DOM
    /// （轻松上万个节点），必须整棵跳过——否则广度优先遍历会先被网页内容填满预算。
    private static let webContentAXRole = "AXWebArea"

    /// 从辅助功能树里读 Firefox 系浏览器的地址栏。
    ///
    /// **只对没有 AppleScript 网址接口的浏览器使用**（knownUnscriptableBrowsers）。
    /// Firefox 从来就没有提供过一个可供用户拒绝的自动化开关，所以这里不存在绕过任何
    /// 用户决定的问题，用的是家庭已经知情并授予的辅助功能权限。
    ///
    /// 反过来，**绝不能**把这条路当作 Chromium 系浏览器的兜底：那边用户如果在系统
    /// 授权框上点了"不允许"，那是一次明确的拒绝，换一条通道去取同样的数据就是在
    /// 规避用户刚刚做出的安全决定——那已经不是守护，是欺骗。
    private func addressBarURLViaAccessibility(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        // 从**焦点窗口**起步，而不是从应用根节点：应用根下面还挂着菜单栏和其他窗口，
        // 从它开始等于先把预算花在孩子此刻并没有在看的东西上。
        guard let focused = axAttribute(axApp, kAXFocusedWindowAttribute as String),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }

        // 广度优先，深度和访问节点数都卡死：地址栏固定在窗口 → 工具栏这几层里
        // （实测 depth 6），不设上限的话每分钟一次心跳都要空跑一遍整棵界面树。
        //
        // 两处修正，正是"Firefox 有时读得到地址栏、有时读不到"的成因：
        // ① 遇到 AXWebArea 整棵跳过。网页内容的辅助功能树轻松上万个节点，而它和地址栏
        //    在同一层的兄弟位置上——广度优先会把这上万个节点排在地址栏所在的深层之前，
        //    预算在到达地址栏之前就被网页内容吃光了，页面越复杂越容易读不到。
        // ② 预算耗尽时 break 而不是 continue。continue 只是不再展开这个节点，循环还要
        //    把队列里剩下的（可能成千上万个）节点一个个弹完才结束，白白空转。
        var queue: [(element: AXUIElement, depth: Int)] = [(focused as! AXUIElement, 0)]
        var visited = 0
        while !queue.isEmpty {
            let (element, depth) = queue.removeFirst()
            visited += 1
            if depth > 10 || visited > 1200 { break }
            if axAttribute(element, "AXDOMIdentifier") as? String == Self.firefoxURLBarDOMIdentifier {
                guard let raw = axAttribute(element, kAXValueAttribute as String) as? String else { return nil }
                return normalizedAddressBarURL(raw)
            }
            if axAttribute(element, kAXRoleAttribute as String) as? String == Self.webContentAXRole { continue }
            if let children = axAttribute(element, kAXChildrenAttribute as String) as? [AXUIElement] {
                for child in children { queue.append((child, depth + 1)) }
            }
        }
        return nil
    }

    private func axAttribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
    }

    /// 地址栏里显示的文本 → 可以当链接用的 URL；判断不了就返回 nil。
    ///
    /// 两件事必须处理，否则家长端会渲染出点不开的假链接：
    /// 1. Firefox 显示时会把 `https://` 前缀藏起来，读出来的是 `zh.wikipedia.org/...`，
    ///    要把 scheme 补回去（补 https，今天绝大多数站点如此；补错也只是链接跳一次转）；
    /// 2. 用户正在地址栏里打字时，这里读到的是半截搜索词而不是网址——带空格、或者
    ///    既没有点号也没有 scheme 的，一律当作"还不是网址"丢弃。
    private func normalizedAddressBarURL(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        // about:/file:/view-source: 这类本身就是完整位置，原样保留
        if let scheme = text.range(of: "://")?.lowerBound, text.distance(from: text.startIndex, to: scheme) > 0 {
            return text
        }
        if text.hasPrefix("about:") || text.hasPrefix("file:") || text.hasPrefix("view-source:") {
            return text
        }
        guard text.contains(".") else { return nil }   // 没有点号 → 多半是正在输入的搜索词
        return "https://" + text
    }

    /// 有 AppleScript 字典但没有 URL 接口的浏览器：明确归类成"能力边界"而不是
    /// "未授权"，避免家长端对着 Firefox 反复提示去授权一个根本不存在的开关。
    static let knownUnscriptableBrowsers: Set<String> = [
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "org.torproject.torbrowser",
        "com.apple.SafariViewService"
    ]

    /// 前台浏览器因自动化权限缺失而拿不到 URL 时广播，由 AppDelegate 节流后引导用户授权
    static let browserAutomationBlockedNotification = Notification.Name("BigDaddyBrowserAutomationBlocked")

    /// Accessibility 兜底：读焦点窗口的 AXTitle。需要辅助功能授权（同样受 dev 构建
    /// 签名不稳定影响），但在已授权时能在屏幕录制权限缺失的情况下仍拿到标题。
    private func accessibilityWindowTitle(pid: pid_t) -> String {
        guard AXIsProcessTrusted() else { return "" }
        let appElement = AXUIElementCreateApplication(pid)
        var focusedWindow: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindow) == .success,
              let window = focusedWindow, CFGetTypeID(window) == AXUIElementGetTypeID() else { return "" }
        // 按 API 契约这里恒为 AXUIElement，但这是无人值守的后台进程，每次心跳都会
        // 走到这里——用 guard + 运行时类型校验而非强制转换，任何异常都优雅返回空，
        // 不能因为一次意外的返回类型让整个客户端崩溃。
        let axWindow = window as! AXUIElement
        var titleValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleValue) == .success,
              let title = titleValue as? String else { return "" }
        return title
    }

    /// 给定"哪些屏最终进了本轮上传"（按原始显示器顺序排列的 index 列表，1 恒代表主屏，
    /// 见 orderedDisplays/onlineDisplayIDs），算出主屏画面在上传结果里的 1-based 位置。
    ///
    /// 单独拆成纯函数是因为这正是上一版出过错的地方：曾经直接假设"payload 第一张就是
    /// 主屏"，但主屏静止不变时恰恰最容易被按屏去重跳过，副屏反而会排到前面——那种情况
    /// 下第一张其实是副屏，家长会收到一封把副屏错认成主屏的邮件。这里改成按 index 精确
    /// 定位，index 里找不到 1 就说明主屏这次没有被上传，返回 nil，调用方不该再瞎猜。
    static func mainScreenPosition(includedOriginalIndices: [Int]) -> Int? {
        guard let offset = includedOriginalIndices.firstIndex(of: 1) else { return nil }
        return offset + 1
    }

    /// 截图上传专用 session。
    ///
    /// **不能用 `URLSession.shared`**：它的 `timeoutIntervalForRequest` 默认 60 秒，而这条
    /// 路径在服务端的预算是「AI 研判最长 12 秒 + 四个通知渠道并行投递 65 秒」。用默认值
    /// 会在后端还在正常投递时就超时，客户端随即重传——同一张图重复调一次模型、家长收到
    /// 两条一模一样的通知。
    ///
    /// 注意这个错配**在加 AI 之前就已经存在**（60 < 65），只是当时重传的代价仅仅是多一封
    /// 邮件，没人注意到。服务端有幂等键（bigdaddy:aireview:idem:）兜底，但不该靠兜底来
    /// 掩盖一个错的超时值。
    private static let uploadSession: URLSession = {
        let configuration = directConfiguration()
        configuration.timeoutIntervalForRequest = 100
        configuration.timeoutIntervalForResource = 120
        return URLSession(configuration: configuration)
    }()

    private static let apiSession = URLSession(configuration: directConfiguration())

    /// 连后端一律直连，不走系统代理（空字典表示不用代理，nil 才是跟随系统设置）。孩子开着翻墙
    /// 软件的系统代理时，请求会先连到 127.0.0.1 上的代理，而过滤扩展在那一段认不出发起程序：
    /// 白名单模式下 BigDaddy 自己的请求会被当成普通网站拦掉，孩子也能在代理规则里把后端域名
    /// 屏蔽掉，让家长收不到上报。
    private static func directConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [:]
        return configuration
    }

    /// 把 N 张截图拼成一个 multipart body：每张一个**同名** `file` 部分，后端按
    /// `@RequestParam("file") MultipartFile[]` 收成数组，顺序即屏幕编号（幸存的主屏在前）。
    ///
    /// 手写 multipart 最容易错的是分隔符：每个部分的数据后面必须有 CRLF 才能接下一条
    /// `--boundary`，最后一条是 `--boundary--`。错一个字节，服务端要么少收一个部分、
    /// 要么整个请求解析失败——而这类错误只在真机上传时才暴露，所以单独拆出来做纯函数
    /// 并加了测试。
    /// 各张图片的字节按顺序拼接后的 SHA-256（十六进制）。与服务端
    /// BigDaddyDeviceAuthService.requireFingerprintForUpload 的算法逐字节对应。
    static func screenshotContentHash(images: [Data]) -> String {
        var hasher = SHA256()
        for image in images { hasher.update(data: image) }
        return hasher.finalize().hex
    }

    static func multipartBody(boundary: String, images: [Data]) -> Data {
        var body = Data()
        for (index, imageData) in images.enumerated() {
            // filename 带上编号只是为了抓包/日志可读，后端不依赖它来判断这是第几块屏。
            let filename = images.count > 1 ? "screen-\(index + 1).jpg" : "screenshot.jpg"
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
            body.append(imageData)
            body.append("\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }

    /// 一次请求把本轮所有屏幕的截图发上去：multipart 里放 N 个同名的 `file` 部分，
    /// 顺序即屏幕编号（主屏在前，见下方 `mainScreenPosition` 参数的说明）。后端据此
    /// 合成"一封多附件邮件 + 一次 sendMediaGroup"，家长收到的是一条包含全部屏幕的通知，
    /// 而不是每块屏各来一条。
    ///
    /// - Parameter mainScreenPosition: 主屏画面在 `images` 里的 1-based 位置；主屏这次
    ///   没有被上传（定时截图按屏去重跳过了未变化的主屏、或单独抓取失败）时传 nil。
    ///   不能想当然认为"第 1 张就是主屏"：`payload` 是按屏去重后**幸存**的画面拼出来的，
    ///   主屏静止不变时恰恰最容易被跳过、副屏反而在前——后端如果不看这个字段、只按位置
    ///   猜"第 1 张是主屏"，会在这种情况下把错误的画面标成主屏发给家长。
    ///
    /// - Parameter unchangedScreens: 本轮画面与上一轮完全一致的屏幕在 `images` 里的位置
    ///   （1-based）。只在 AI 模式下有值——它进服务端的研判提示词，是判断"挂机 / 暂停的
    ///   播放器"最便宜的一条证据。
    /// - Parameter audioActive / displaySleepPrevented: **判不出时传 nil**，服务端渲染成
    ///   "未知"。用 false 冒充"确定没有"会让模型排除掉一个其实成立的可能。
    func uploadScreenshots(images: [Data], activeApp: String, windowTitle: String, activeUrl: String,
                           mainScreenPosition: Int?, unchangedScreens: [Int] = [],
                           audioActive: Bool? = nil, displaySleepPrevented: Bool? = nil,
                           sleepAssertionOwner: String? = nil,
                            activeBundleId: String? = nil, backgroundApps: [String] = [],
                            reason: String? = nil) async throws -> Data {
        let method = "POST"
        let boundary = "BigDaddy-Upload-\(UUID().uuidString)"
        var components = URLComponents(url: baseURL.appendingPathComponent("/bigdaddy/client/screenshot"), resolvingAgainstBaseURL: false)!
        var queryItems = [
            URLQueryItem(name: "activeAppName", value: activeApp),
            URLQueryItem(name: "activeWindowTitle", value: windowTitle.isEmpty ? nil : windowTitle),
            URLQueryItem(name: "activeUrl", value: activeUrl.isEmpty ? nil : activeUrl),
            URLQueryItem(name: "mainScreenPosition", value: mainScreenPosition.map(String.init)),
            // 空数组时整个参数省略，而不是发一个空串：Spring 会把空串绑成 [""] 再解析失败。
            URLQueryItem(name: "unchangedScreens",
                         value: unchangedScreens.isEmpty ? nil : unchangedScreens.map(String.init).joined(separator: ",")),
            URLQueryItem(name: "audioActive", value: audioActive.map { $0 ? "true" : "false" }),
            URLQueryItem(name: "displaySleepPrevented", value: displaySleepPrevented.map { $0 ? "true" : "false" }),
            URLQueryItem(name: "sleepAssertionOwner", value: sleepAssertionOwner),
            // activeAppName 上报的是 localizedName，**随系统语言变化**（中文系统下
            // Safari 是"Safari浏览器"）。家长在 Dashboard 上按提示输入 "Safari" 建的规则
            // 因此永远匹配不上，而界面上它一直列着。bundle id 与语言无关，是这类规则
            // 唯一可靠的锚点——这和本文件 1170 行那段"浏览器按 bundle id 匹配"是同一个理由。
            URLQueryItem(name: "activeBundleId", value: activeBundleId),
            // 重点关注名单承诺"前后台出现即深查"，而"前台挂着作业、后台开着 B 站"正是它
            // 最主要的场景。空数组时整个参数省略，理由同 unchangedScreens。
            URLQueryItem(name: "backgroundApps",
                         value: backgroundApps.isEmpty ? nil : backgroundApps.joined(separator: ","))
        ]
        if let reason, !reason.isEmpty {
            queryItems.append(URLQueryItem(name: "reason", value: reason))
        }
        components.queryItems = queryItems
        
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // 图片字节也要进签名：multipart 正文整体不参与规范串，所以单独对"各张图片按顺序
        // 拼接"算一个 SHA-256，放进请求头并顶替规范串里的正文哈希。服务端先按它验签，
        // 再核对它与实际收到的图片一致。**要求后端已支持这个请求头**——旧后端会按空正文
        // 哈希验签，结果是 401。
        let contentHash = Self.screenshotContentHash(images: images)
        request.setValue(contentHash, forHTTPHeaderField: "X-Device-Content-SHA256")
        request.httpBody = Self.multipartBody(boundary: boundary, images: images)
        return try await send(request, signingContentHash: contentHash, via: Self.uploadSession)
    }

    /// 截图实际发生时广播，供 UI 层给孩子端即时可见提示
    static let screenshotSentNotification = Notification.Name("BigDaddyScreenshotSent")
    /// screenshotSentNotification 的 userInfo 键：本轮实际发出去的截图张数（多屏时 > 1）
    static let screenshotCountKey = "BigDaddyScreenshotCount"
    /// screenshotSentNotification 的 userInfo 键：本轮截图是否被后端 AI 研判判定正常而静默过滤（Bool）
    static let screenshotAiSilentKey = "BigDaddyScreenshotAiSilent"

    /// 截屏与上传尝试的完整结果，供 UI 反馈与命令回执精确判断
    enum CaptureResult: Sendable, Equatable {
        case sent(screenCount: Int)
        case aiSilent(screenCount: Int)
        case notDelivered(reason: String)
        case disabledOrUnbound
        case missingPermission
        case noDisplaysOrResizeFailed
        case unchangedSkipped
        case uploadFailed(String)

        var succeeded: Bool {
            switch self {
            case .sent, .aiSilent:
                return true
            default:
                return false
            }
        }
    }
    /// 自动路径（定时/家长下发命令）因缺屏幕录制权限而静默放弃截图时广播。手动测试
    /// （关于面板里点"测试截图"）不广播这个——用户当时就看着"关于"面板，⚠️ 按钮本身
    /// 已经是最直接的提示，不需要再额外弹一条本机通知重复同一件事。
    static let screenshotMissingPermissionNotification = Notification.Name("BigDaddyScreenshotMissingPermission")

    /// 把截图按"最大宽度"等比缩小到严格的目标像素尺寸，只缩不放。
    ///
    /// 之前用 `NSImage(size:).lockFocus()` 缩放：lockFocus 会按主屏 backing scale 建后备
    /// 存储，Retina（2x）上一张 640 点宽的 NSImage 导出后其实是 1280 像素——家长把
    /// "截图最大宽度"设成 640，实际收到的截图却是 1280，压缩质量也因为像素翻倍、体积
    /// 常年顶到 300KB 上限而被 compressToTargetSize 反复强压、家长设的挡位形同虚设。
    /// 这里改成直接建一张"精确像素尺寸"的 CGBitmapContext 把源图画进去，输出宽度严格
    /// 等于 targetWidth，与屏幕是不是 Retina 无关。
    private func resizeToMaxWidth(_ image: CGImage, maxWidth: Int) -> NSBitmapImageRep? {
        let srcWidth = image.width
        let srcHeight = image.height
        guard srcWidth > 0, srcHeight > 0 else { return nil }
        // 只缩不放：源图本来就比目标窄时保持原尺寸
        let targetWidth = min(max(1, maxWidth), srcWidth)
        let targetHeight = max(1, Int((Double(srcHeight) * Double(targetWidth) / Double(srcWidth)).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled)
    }

    /// 按家长在家长中心选的压缩质量档位（30/40/50/65/80%）直接编码，不再事后偷偷改档。
    ///
    /// 这里原来有一个"目标字节数"上限（300KB），超出就一路把 quality 往下砍到满足为止。
    /// 问题是：真实截图（代码编辑器、文字密集的界面）远比纯色测试图复杂，在"截图最大
    /// 宽度"960px 时，65%/80% 档位编出来的 JPEG 常年就是 300~460KB 左右，稳定超过这个
    /// 上限——于是 65% 被偷偷砍到约 55%，80% 被一路砍到约 50%，跟直接选 50% 编出来的
    /// 效果几乎一样。家长选的档位形同虚设，65%/80% 永远看不到自己选的画质，这正是
    /// "调质量肉眼看不出区别、80% 也不像该有的清晰度"的根因。
    ///
    /// 现在改成：直接按选定档位编码，不做任何隐藏降级。"压缩质量"和"截图最大宽度"是
    /// 两个独立、彼此正交的档位选择，文件大小已经由二者的固定挡位表共同界定上限——
    /// 用最宽 1280px + 最高 80% 质量、即便是完全随机噪声这种 JPEG 最坏情况也只有约
    /// 1MB，远低于 Telegram Bot API（10MB）、邮件附件、后端 100MB 上传上限里的任何一个，
    /// 没有必要为了凑一个 300KB 的软上限而牺牲用户的实际选择。
    /// 只保留一个远高于正常挡位组合上限、几乎不会触发的兜底：真出现异常导致体积
    /// 离谱地大，也不至于把一张截图挂到几十 MB 拖垮上传/转发。
    private func compressToTargetSize(_ rep: NSBitmapImageRep, startQuality: Double) -> Data {
        let hardCapBytes = 8 * 1024 * 1024
        let data = rep.representation(using: .jpeg, properties: [.compressionFactor: startQuality]) ?? Data()
        guard data.count > hardCapBytes else { return data }
        // 只有真撞到这个远高于正常情况的兜底时才降级，且尽量少降：每次减 0.1，
        // 到 0.1 为止；正常挡位组合下这段代码路径不会被执行到。
        var quality = startQuality
        var fallback = data
        while fallback.count > hardCapBytes && quality > 0.1 {
            quality = max(0.1, quality - 0.1)
            if let smaller = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) {
                fallback = smaller
            } else {
                break
            }
        }
        return fallback
    }

    /// 一台显示器的一帧画面，连同它的身份信息：`index`/`total` 用于在通知里标出
    /// "这是第几块屏"，`displayID` 用于按屏各自做相似度去重。
    struct CapturedDisplay {
        let displayID: CGDirectDisplayID
        let index: Int
        let total: Int
        let image: CGImage
    }

    /// 抓取**所有**在线显示器各一帧画面。macOS 14+ 走 ScreenCaptureKit（`CGDisplayCreateImage`
    /// 已在 macOS 15 被废除，目前仅靠向后兼容仍能运行，随时可能被移除）；更早的系统
    /// 保留旧路径——SCK 的单帧截图 API `SCScreenshotManager` 本身要求 macOS 14。
    ///
    /// 为什么必须遍历而不是只抓主屏：孩子接了外接显示器时，"主屏"只是带菜单栏的那一块。
    /// 把游戏/视频放在副屏、主屏留个文档，家长收到的截图就完全无害——而同一次上传里的
    /// 「正在使用的软件/窗口标题」取自前台窗口、与显示器无关，于是通知里会写着某游戏、
    /// 附件却是那份文档，比不发更误导。这条路径此前只取 `CGMainDisplayID()`，副屏内容
    /// 从来没有被采集过。
    ///
    /// 顺序固定为"主屏在前，其余按屏幕从左到右"：家长每次收到的第 1 张都是主屏，
    /// 屏幕编号不会因为系统返回顺序变动而在两次截图之间对调。
    ///
    /// 关键：`SCDisplay.width/height` 的单位是"点"，而 `SCStreamConfiguration.width/height`
    /// 的单位是"像素"。之前直接把点数赋给像素数，等于在 Retina（2x）屏上按 1x 半分辨率
    /// 抓取——文字/界面的次像素抗锯齿细节整帧丢失，图像发虚。这种"发虚/模糊"是分辨率
    /// 损失造成的，跟 JPEG 压缩质量无关，所以家长把质量从 40% 调到 80% 也几乎看不出区别
    /// （源图本来就没多少细节可供 JPEG 保留或丢弃）。改成按显示器原生像素分辨率抓取，
    /// 再交给下游 resizeToMaxWidth 做高质量降采样到 compressMaxWidth——同样的目标宽度下，
    /// "先原生抓取、再降采样"远比"直接 1x 抓取"清晰（等效于超采样抗锯齿）。
    private func captureAllDisplayImages() async -> [CapturedDisplay] {
        if #available(macOS 14.0, *) {
            let displays: [SCDisplay]
            let selfWindows: [SCWindow]
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                displays = orderedDisplays(content.displays)
                // 排除当前进程自身的所有窗口（如"软件版本与运行状态"面板），避免遮挡屏幕真实画面
                let currentPid = NSRunningApplication.current.processIdentifier
                selfWindows = content.windows.filter { $0.owningApplication?.processID == currentPid }
            } catch {
                NSLog("BigDaddy: ScreenCaptureKit content query failed: \(error.localizedDescription)")
                return []
            }
            guard !displays.isEmpty else {
                NSLog("BigDaddy: ScreenCaptureKit returned no displays.")
                return []
            }
            var captured: [CapturedDisplay] = []
            for (offset, display) in displays.enumerated() {
                let filter = SCContentFilter(display: display, excludingWindows: selfWindows)
                let configuration = SCStreamConfiguration()
                // 用 CGDisplayMode 拿当前显示模式的原生像素尺寸；拿不到就回退到点数（退化为
                // 旧的 1x 行为，至少不崩）。宽高都按原生像素设，保持长宽比、避免拉伸/加黑边。
                let (pixelWidth, pixelHeight) = nativePixelSize(displayID: display.displayID,
                                                                fallbackWidth: display.width,
                                                                fallbackHeight: display.height)
                configuration.width = pixelWidth
                configuration.height = pixelHeight
                configuration.showsCursor = false
                do {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                    captured.append(CapturedDisplay(displayID: display.displayID,
                                                    index: offset + 1,
                                                    total: displays.count,
                                                    image: image))
                } catch {
                    // 单块屏抓失败（例如刚被拔掉）不该连累其余屏幕：记录后继续，
                    // 家长至少还能收到其他屏的画面。
                    NSLog("BigDaddy: ScreenCaptureKit capture failed for display \(display.displayID): \(error.localizedDescription)")
                }
            }
            return captured
        } else {
            // CGDisplayCreateImage 本身就返回原生像素，旧系统路径不受上述点/像素问题影响。
            let ids = onlineDisplayIDs()
            var captured: [CapturedDisplay] = []
            for (offset, displayID) in ids.enumerated() {
                guard let image = CGDisplayCreateImage(displayID) else {
                    NSLog("BigDaddy: CGDisplayCreateImage failed for display \(displayID).")
                    continue
                }
                captured.append(CapturedDisplay(displayID: displayID,
                                                index: offset + 1,
                                                total: ids.count,
                                                image: image))
            }
            return captured
        }
    }

    /// 主屏在前，其余按屏幕排布从左到右（同 x 时从上到下）。`SCShareableContent.displays`
    /// 的顺序没有文档保证，不排序的话屏幕编号可能在两次截图之间对调。
    @available(macOS 14.0, *)
    private func orderedDisplays(_ displays: [SCDisplay]) -> [SCDisplay] {
        let mainID = CGMainDisplayID()
        return displays.sorted { lhs, rhs in
            if (lhs.displayID == mainID) != (rhs.displayID == mainID) {
                return lhs.displayID == mainID
            }
            return displaySortKey(lhs.displayID) < displaySortKey(rhs.displayID)
        }
    }

    /// 旧系统路径的显示器列表，排序规则同 orderedDisplays。
    private func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return [CGMainDisplayID()]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return [CGMainDisplayID()]
        }
        let mainID = CGMainDisplayID()
        return ids.prefix(Int(count)).sorted { lhs, rhs in
            if (lhs == mainID) != (rhs == mainID) {
                return lhs == mainID
            }
            return displaySortKey(lhs) < displaySortKey(rhs)
        }
    }

    /// 按显示器在桌面坐标系里的位置排序；displayID 兜底，保证顺序稳定且唯一。
    private func displaySortKey(_ displayID: CGDirectDisplayID) -> (Double, Double, Double) {
        let bounds = CGDisplayBounds(displayID)
        return (bounds.origin.x, bounds.origin.y, Double(displayID))
    }

    /// 返回指定显示器当前显示模式的原生像素尺寸；无法获取时回退到传入的点数尺寸。
    private func nativePixelSize(displayID: CGDirectDisplayID, fallbackWidth: Int, fallbackHeight: Int) -> (Int, Int) {
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            let w = mode.pixelWidth
            let h = mode.pixelHeight
            if w > 0 && h > 0 { return (w, h) }
        }
        return (fallbackWidth, fallbackHeight)
    }

    /// AI 模式下的截图宽度下限。家长选的清晰度档位仍然生效，但不低于这个值。
    ///
    /// 640px + 质量 0.5 下，一个占屏幕 1/9 的画中画只剩约 210×120 像素——模型能看出
    /// "那里有个视频在播"，却认不出**是什么**。于是提示词里强制要求的"具体可核对依据"
    /// 交不出来，家长收到的那句说明就退化成"副屏似乎在播放视频"，一句废话。
    /// Flash 档的图片按 tile 计费，768→1024 的增量在这个调用频次下可以忽略。
    private var effectiveMaxWidth: Int {
        config.allowScreenshotAiProcessing ? max(config.compressMaxWidth, 1024) : config.compressMaxWidth
    }

    /// 返回截屏上传尝试的详细结果（用于命令回执与 UI 反馈：截图被禁用/无权限/上传失败
    /// 都不应该回执 SUCCEEDED，此前命令通道无条件回执成功，是一种"假成功"）。
    @discardableResult
    func captureAndSendScreenshot(reason: String) async -> CaptureResult {
        // 未绑定设备只做最基础登记、不采集行为明细——这是给孩子看的明确承诺（见「守护
        // 说明」弹窗）。screenshotEnabled 单独判断不够：解绑时 refreshConfig() 只翻转
        // bound、刻意保留 screenshotEnabled 原值（不能用"未绑定"信号覆盖整份本地配置），
        // 所以"曾经绑定且开过截图的设备被解绑后"，光看 screenshotEnabled 这一个字段
        // 会认为截图仍应该继续——实际发生过：这个函数在 pollCommands（已有 config.bound
        // 门禁）之外还有定时和手动两条路径，此前都没有独立的 bound 检查，真的会在未绑定
        // 状态下截屏（哪怕上传大概率被后端拒收，本机截屏动作本身已经发生）。
        guard config.bound else {
            NSLog("BigDaddy: device not bound, ignoring capture request (reason: \(reason)).")
            return .disabledOrUnbound
        }
        // screenshotEnabled 由后端配置控制，默认关闭。
        // 任何路径（定时/手动/命令）都必须在开启后才允许截屏，命令通道不再绕过此开关。
        guard config.screenshotEnabled else {
            NSLog("BigDaddy: screenshot disabled, ignoring capture request (reason: \(reason)).")
            return .disabledOrUnbound
        }
        // 凭据失效时上传必然 401，不白截一轮；恢复后下一轮照常。
        guard !credentialsInvalid else { return .uploadFailed("device credentials invalid") }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            // 手动测试（关于面板里点"测试截图"）时用户本来就正看着"关于"窗口，⚠️ 按钮
            // 已经是最直接的提示，不用再广播；只有自动路径（定时/命令）静默失败时才广播，
            // 让 UI 层决定要不要用一条节流过的本机通知主动提醒用户（见 AppDelegate）。
            if reason != "manual" {
                await MainActor.run {
                    NotificationCenter.default.post(name: BigDaddyClient.screenshotMissingPermissionNotification, object: nil)
                }
            }
            return .missingPermission
        }
        let captures = await captureAllDisplayImages()
        guard !captures.isEmpty else { return .noDisplaysOrResizeFailed }
        pruneStaleDisplayFingerprints(keeping: Set(captures.map { $0.displayID }))

        // 相似度去重只对"定时截图"有意义——静态屏幕下每隔几分钟发一张几乎一样的图纯属
        // 噪音。手动测试（manual）和家长下发的命令（command）都是一次明确的"现在就给我
        // 一张"的请求，必须无条件发送：之前 manual 也走去重，导致静态屏幕下点"测试截图"
        // 悄无声息、什么都没发，被误判成功能坏了。
        //
        // 按屏各自判定，而不是"整轮一起跳过"：主屏挂着静止的文档、副屏在放视频是多屏
        // 下最常见的形态，用整轮判定会被静止的主屏一票否决，副屏再热闹也一张都发不出去。
        // 注意去重必须对每块屏都跑一遍（不能因为已经决定要发就短路），否则被跳过的那块
        // 屏指纹不更新，下一轮它会拿几轮前的旧帧来比。
        var payload: [Data] = []
        // captures 里"最终进入本轮上传"的那些条目，各自在原始显示器列表里的 index
        // （1-based，见 captureAllDisplayImages）——用于之后定位主屏在 payload 里的位置。
        var includedOriginalIndices: [Int] = []
        // 本轮画面与上一轮完全一致的屏幕，在 payload 里的位置（1-based）。随上传一起
        // 报给服务端进 AI 的提示词：「副屏画面与 15 分钟前完全一致」几乎等价于挂机、
        // 暂停的播放器或游戏挂机——零 token 成本的强信号。
        var unchangedScreens: [Int] = []

        let aiMode = config.allowScreenshotAiProcessing

        // 去重必须对每块屏都跑一遍（不能因为已经决定要发就短路），否则被跳过的那块屏
        // 指纹不更新，下一轮它会拿几轮前的旧帧来比。这一条在两种模式下都成立。
        //
        // AI 模式下换用分块判定：8×8 全局平均会把"角落里 1/16 面积的画中画"当成没变化，
        // 而那恰恰是开启 AI 模式最主要的目的。见 isImageSimilarToLastBlockwise。
        var similarity: [Int: Bool] = [:]
        for capture in captures {
            similarity[capture.index] = aiMode
                ? isImageSimilarToLastBlockwise(cgImage: capture.image, displayID: capture.displayID)
                : isImageSimilarToLast(cgImage: capture.image, displayID: capture.displayID)
        }

        // AI 模式下改成 all-or-nothing：所有屏都相似才整轮跳过，只要有一块屏变化就全部
        // 上传。省钱效果几乎不变（整轮跳过才是省的大头），但**按屏丢图会毁掉隐蔽分心
        // 的判据**——「主屏挂着静止的作业文档、副屏在放视频」是多屏下最常见的形态，
        // 按屏去重只会上传副屏，服务端拿到一张孤零零的视频画面，没有"前台是学习软件"
        // 的对照物；反过来主屏在动、副屏是暂停的播放器时，副屏被跳过，直接漏报。
        let allSimilar = !similarity.isEmpty && similarity.values.allSatisfy { $0 }
        if reason == "scheduled" && aiMode && allSimilar {
            NSLog("BigDaddy: all displays unchanged (AI mode), skip this round entirely.")
            return .unchangedSkipped
        }

        for capture in captures {
            let similar = similarity[capture.index] ?? false
            // 非 AI 模式保持原行为一个字节不变：按屏各自跳过。
            if reason == "scheduled" && similar && !aiMode {
                NSLog("BigDaddy: Screenshot for display \(capture.index)/\(capture.total) is similar to the last one, skip sending.")
                continue
            }
            guard let rep = resizeToMaxWidth(capture.image, maxWidth: effectiveMaxWidth) else {
                NSLog("BigDaddy: Screenshot resize failed for display \(capture.index)/\(capture.total), skip sending.")
                continue
            }
            payload.append(compressToTargetSize(rep, startQuality: config.compressQuality))
            includedOriginalIndices.append(capture.index)
            if similar {
                unchangedScreens.append(payload.count)
            }
        }
        guard !payload.isEmpty else { return .noDisplaysOrResizeFailed }
        // 主屏画面在 payload 里的位置（1-based）；主屏这次没能进 payload（被去重跳过、
        // 或单独抓取/压缩失败）就是 nil。不能靠"payload[0] 就是主屏"这种位置假设——
        // 主屏静止不变时恰恰最容易被去重跳过，副屏反而会排到前面。
        let mainScreenPosition = Self.mainScreenPosition(includedOriginalIndices: includedOriginalIndices)

        // 前台窗口信息与显示器无关，整轮只取一次：一是本来就只有一个前台窗口，二是
        // activeWindowInfo() 会走 AppleScript/AX，每块屏各调一次纯属放大开销与阻塞面。
        // 同 sendHeartbeat：把可能阻塞的 AppleScript/AX 调用放进 Task.detached，
        // 不依赖"这里执行时已经离开主线程"这种由 ScreenCaptureKit 内部调度决定、
        // 未来系统版本随时可能变化的隐式假设。
        let activeApp = Self.currentActiveAppName()
        let (windowTitle, activeUrl) = await Task.detached(priority: .utility) { [self] in
            self.activeWindowInfo()
        }.value

        // 音频与息屏断言：只在 AI 模式下采集。非 AI 模式下服务端根本不会用到它们，
        // 白白多两次系统调用，而且"能采集就采集"会让这两个信号出现在孩子端的守护记录
        // 里却查不出用途——采什么、为什么采，必须和功能开关一一对应。
        let audioActive = aiMode ? systemAudioActive() : nil
        let sleepAssertion = aiMode ? displaySleepAssertion() : nil
        // bundle id 与后台应用列表：同样只在 AI 模式下采集。非 AI 模式服务端用不到，
        // 而"能采就采"会让这两项出现在孩子端的守护记录里却查不出用途——采什么、为什么采，
        // 必须和功能开关一一对应（同 audioActive / sleepAssertion 的处置）。
        let activeBundleId = Self.currentActiveBundleId(aiMode: aiMode)
        let backgroundApps = aiMode ? Self.backgroundAppNames() : []

        do {
            // 所有屏幕放在同一次上传里：后端据此合成一封多附件邮件 / 一次 sendMediaGroup，
            // 家长收到的是一条完整通知。拆成多次上传的话，后端无从知道这几张属于同一轮，
            // 只能各发各的，家长那边就是几条元数据一模一样、分不清谁是谁的重复推送。
            // 交出去之前先记：图**已经离开这台电脑**这件事，在收到响应前就已经发生了。
            // 等成功再记的话，一次超时失败就等于这次外发从未被记录过——而这条守护记录
            // 是给孩子看的知情承诺，不是给我们看的成功日志。
            if aiMode {
                AuditLog.record("SCREENSHOT_AI_REVIEW_SENT screens=\(payload.count) provider=third-party")
            }
            let responseData = try await uploadScreenshots(images: payload, activeApp: activeApp,
                                                           windowTitle: windowTitle, activeUrl: activeUrl,
                                                           mainScreenPosition: mainScreenPosition,
                                                           unchangedScreens: unchangedScreens,
                                                           audioActive: audioActive,
                                                           displaySleepPrevented: sleepAssertion?.prevented,
                                                           sleepAssertionOwner: sleepAssertion?.owner,
                                                           activeBundleId: activeBundleId,
                                                           backgroundApps: backgroundApps,
                                                           reason: reason)
            // 成功发送后更新截图时间
            lastScreenshotAt = trustedNow
            // 知情透明：把本次截图动作写入本机可查看/可导出的守护记录
            AuditLog.record("SCREENSHOT_SENT reason=\(reason) screens=\(payload.count) app=\(activeApp) window=\(windowTitle)")
            // 后端会明确告知是否真的转发成功（而不是只确认"收到了文件"），
            // 未送达时也要如实记录，避免家长/孩子都以为已经发出去了。
            let decoded = try? JSONDecoder.bigDaddy.decode(ApiResponse<ScreenshotUploadResponse>.self, from: responseData)
            let isAiSilent = (decoded?.data.delivered == false && decoded?.data.reason == "AI_FILTERED_SILENT")
            if let decoded, decoded.data.delivered == false {
                // AI 静默是 delivered=false 里**唯一不是故障**的一种：家长选的就是
                // "只在有问题时提醒我"，这一轮 AI 判断没问题，于是什么都没发。
                // 沿用 SCREENSHOT_NOT_DELIVERED 会在孩子的守护记录里留下一长串假的
                // "未送达"，看着像功能坏了，也会让真正的投递故障淹没在里面。
                if decoded.data.reason == "AI_FILTERED_SILENT" {
                    AuditLog.record("SCREENSHOT_AI_FILTERED screens=\(payload.count) verdict=no-alert-needed")
                    NSLog("BigDaddy: Screenshot reviewed by AI, no alert needed.")
                } else {
                    let email = decoded.data.emailStatus ?? "UNKNOWN"
                    let telegram = decoded.data.telegramStatus ?? "UNKNOWN"
                    AuditLog.record("SCREENSHOT_NOT_DELIVERED screens=\(payload.count) reason=\(decoded.data.reason ?? "UNKNOWN") emailStatus=\(email) telegramStatus=\(telegram)")
                    NSLog("BigDaddy: Screenshot uploaded but not delivered to any channel: \(decoded.data.reason ?? "unknown") (email=\(email), telegram=\(telegram))")
                }
            }
            // 即时可见：广播截图事件，UI 层据此闪烁菜单栏图标并弹出本机通知。带上本轮
            // 真正发出去的张数以及是否为 AI 静默过滤。
            let deliveredScreens = payload.count
            await MainActor.run {
                NotificationCenter.default.post(name: BigDaddyClient.screenshotSentNotification,
                                                object: nil,
                                                userInfo: [
                                                    BigDaddyClient.screenshotCountKey: deliveredScreens,
                                                    BigDaddyClient.screenshotAiSilentKey: isAiSilent
                                                ])
            }
            NSLog("BigDaddy: Screenshot uploaded (reason: \(reason), screens: \(payload.count), aiSilent: \(isAiSilent)).")
            if isAiSilent {
                return .aiSilent(screenCount: deliveredScreens)
            } else if let decoded, decoded.data.delivered == false {
                return .notDelivered(reason: decoded.data.reason ?? "UNKNOWN")
            } else {
                return .sent(screenCount: deliveredScreens)
            }
        } catch {
            forgetLastImages(displayIDs: captures.filter { includedOriginalIndices.contains($0.index) }.map(\.displayID))
            if let apiError = error as? BigDaddyAPIError, apiError.isAuthFailure {
                NSLog("BigDaddy: Screenshot upload rejected (401): \(apiError.errorDescription ?? "")")
                markCredentialsInvalid()
                return .uploadFailed("401 Unauthorized")
            }
            NSLog("BigDaddy: Screenshot upload failed: \(error.localizedDescription)")
            return .uploadFailed(error.localizedDescription)
        }
    }

    func pollCommands() async {
        guard config.bound, !credentialsInvalid else { return }
        let data: Data
        do {
            data = try await request(path: "/bigdaddy/client/commands?limit=10", method: "GET", body: nil, signed: true)
        } catch let error as BigDaddyAPIError where error.isAuthFailure {
            markCredentialsInvalid()
            return
        } catch {
            return
        }
        guard let response = try? JSONDecoder.bigDaddy.decode(ApiResponse<[Command]>.self, from: data) else { return }
        let screenshotCommands = response.data.filter { $0.type == "TAKE_SCREENSHOT_NOW" }
        guard !screenshotCommands.isEmpty else { return }
        // 执行"即时截图"前先同步一次最新配置：家长的典型操作就是"在家长中心改完压缩质量/
        // 截图宽度，立刻点测试截图看效果"。不在这里刷新的话，这次截图可能用的还是改之前的配置。
        _ = await refreshConfig()
        for command in screenshotCommands {
            // 按实际结果回执：截图因为未开启/无权限/上传失败而没发生时，家长看到的不能是"成功"。
            let succeeded = (await captureAndSendScreenshot(reason: "command")).succeeded
            await ack(
                commandId: command.commandId,
                status: succeeded ? "SUCCEEDED" : "FAILED",
                message: succeeded ? "Screenshot command processed" : "Screenshot not captured (disabled, missing permission, or upload failed)"
            )
        }
    }

    /// 旗帜首次在孩子屏幕上下拉展示后的回执，供家长在家长中心确认"孩子真的看到了"
    /// （三步走的第三步）。刻意 fire-and-forget：不解析响应、失败也不重试——旗帜每次
    /// 下拉都会打一发（见 AppDelegate 的里程碑排程），单次没送达不影响后续里程碑
    /// 继续尝试，且后端只记第一次，多打几次并无副作用。
    func reportTimeSessionShown(_ sessionId: String) async {
        let body: [String: Any] = ["sessionId": sessionId]
        _ = try? await request(path: "/bigdaddy/client/time-session/shown", method: "POST", body: body, signed: true)
    }

    /// 孩子在到点提醒上点了「我知道了」。与 shown 的回执是两件事：shown 只说明旗帜
    /// 显示过（电脑前可能没人），这一条说明孩子本人此刻就在、并且亲手关掉了提醒。
    /// 后端据此写一条 TIMER_ACKNOWLEDGED 审计，家长在家长中心能看到。
    ///
    /// 同样 fire-and-forget：孩子已经点过按钮、面板也已经收回，这是既成事实；为了一条
    /// 回执把界面卡住或弹错误提示，只会让孩子觉得"这个按钮点了没用"。真丢了就丢了，
    /// 到点本身仍由服务端判定并通知家长，不依赖这条。
    func reportTimeSessionAcknowledged(_ sessionId: String) async {
        let body: [String: Any] = ["sessionId": sessionId]
        _ = try? await request(path: "/bigdaddy/client/time-session/acknowledged", method: "POST", body: body, signed: true)
    }

    // MARK: - 家长与孩子的短消息

    /// 拉一次对话。服务端顺带把家长消息标成"已送达"。失败返回 nil，由下一次 revision 变化或
    /// 配置轮询再试——消息不是实时性到秒的东西，不值得为它做重试循环。
    func fetchMessages() async -> ChatConversation? {
        guard config.bound, !credentialsInvalid else { return nil }
        guard let data = try? await request(path: "/bigdaddy/client/messages", method: "GET", body: nil, signed: true),
              let response = try? JSONDecoder.bigDaddy.decode(ApiResponse<ChatConversation>.self, from: data) else {
            return nil
        }
        lastFetchedMessagesRevision = response.data.revision
        return response.data
    }

    /// 发一条文字或一次时间申请。失败时抛出的错误里 serverMessage 是服务端的错误码
    /// （NO_PARENT_MESSAGE、RATE_LIMITED……），由 ChatText 翻译给孩子看。
    func sendChildMessage(kind: String, text: String?, minutes: Int?) async throws -> ChatConversation {
        var body: [String: Any] = ["kind": kind]
        if let text { body["text"] = text }
        if let minutes { body["minutes"] = minutes }
        let data = try await request(path: "/bigdaddy/client/messages", method: "POST", body: body, signed: true)
        let response = try JSONDecoder.bigDaddy.decode(ApiResponse<ChatConversation>.self, from: data)
        lastFetchedMessagesRevision = response.data.revision
        return response.data
    }

    /// 孩子点了「知道了」「回复」或打开了对话窗口。fire-and-forget 的语义同
    /// reportTimeSessionAcknowledged：界面已经收起，回执丢了也不该打扰孩子。
    func markMessagesRead(_ ids: [String]) async -> ChatConversation? {
        guard !ids.isEmpty else { return nil }
        guard let data = try? await request(path: "/bigdaddy/client/messages/read", method: "POST", body: ["ids": ids], signed: true),
              let response = try? JSONDecoder.bigDaddy.decode(ApiResponse<ChatConversation>.self, from: data) else {
            return nil
        }
        lastFetchedMessagesRevision = response.data.revision
        return response.data
    }

    func verifyExitPassword(_ value: String) async -> ParentCodeCheck {
        // 未绑定设备没有家长账户可以生成临时验证码，允许直接退出。
        // 已绑定设备必须始终远程校验——不能因为本地状态判断就跳过，
        // 否则任意 6 位数字都能绕过退出确认（曾经的漏洞：旧代码在
        // config.exitPasswordHash == nil 时直接放行，而该字段现在恒为空）。
        guard config.bound else {
            return .approved
        }
        let body: [String: Any] = [
            "exitPassword": value
        ]
        do {
            let data = try await request(path: "/bigdaddy/client/verify-exit", method: "POST", body: body, signed: true)
            let approved = try JSONDecoder.bigDaddy.decode(ApiResponse<Bool>.self, from: data).data
            return approved ? .approved : .rejected
        } catch let error as BigDaddyAPIError where error.isAuthFailure {
            // 密码校验本身仍然失败关闭（不能因为凭据失效就放行退出），但顺带标记失效，
            // 让后台轮询下一轮走 register() 发现"设备已解绑"，而不是让这个弹窗卡死用户。
            NSLog("BigDaddy: verifyExitPassword rejected (401): \(error.errorDescription ?? "")")
            markCredentialsInvalid()
            return .disconnected
        } catch let error as BigDaddyAPIError where error.statusCode == 400 {
            return .rejected
        } catch {
            NSLog("BigDaddy: verifyExitPassword request failed: \(error.localizedDescription)")
            return .unreachable
        }
    }

    private func ack(commandId: String, status: String, message: String) async {
        let body: [String: Any] = [
            "status": status,
            "message": message,
            "completedAt": BigDaddyDateFormatter.iso8601.string(from: trustedNow)
        ]
        _ = try? await request(path: "/bigdaddy/client/commands/\(commandId)/ack", method: "POST", body: body, signed: true)
    }

    private func request(path: String, method: String, body: [String: Any]?, signed: Bool, timeout: TimeInterval = 60) async throws -> Data {
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: baseURL.absoluteString + normalizedPath) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var bodyData = Data()
        if let body {
            bodyData = try JSONSerialization.data(withJSONObject: body)
            request.httpBody = bodyData
        }
        return try await send(request, signingContentHash: signed ? SHA256.hash(data: bodyData).hex : nil, via: Self.apiSession)
    }

    /// 发出请求，非 2xx 一律抛 BigDaddyAPIError。signingContentHash 非空表示要带设备签名，
    /// 它就是规范串里的正文哈希。
    ///
    /// 签名请求收到 401 时先看是不是本机时间不对：服务端的时刻就在响应的 Date 头里，与签名时
    /// 用的时刻差得多，就记下它当参照、重新签名再发一次。不这样做的话，系统时间被拨开的 Mac
    /// 一开机就被当成"设备凭据失效"，而重新授权根本解决不了。只重发一次：时间对了仍是 401，
    /// 那就真是凭据问题。
    private func send(_ unsigned: URLRequest, signingContentHash: String?, via session: URLSession) async throws -> Data {
        var clockCorrected = false
        while true {
            var request = unsigned
            request.setValue(identity.fingerprint, forHTTPHeaderField: "X-Device-Fingerprint")
            let sentAt = trustedNow
            if let signingContentHash { sign(&request, contentHash: signingContentHash, at: sentAt) }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return data }
            if http.statusCode == 401, signingContentHash != nil, !clockCorrected,
               let serverNow = http.value(forHTTPHeaderField: "Date").flatMap({ BigDaddyDateParser.httpDate.date(from: $0) }),
               abs(serverNow.timeIntervalSince(sentAt)) > TrustedTimeReference.replacementTolerance {
                noteServerClock(Int64(serverNow.timeIntervalSince1970 * 1000))
                clockCorrected = true
                continue
            }
            let envelope = try? JSONDecoder.bigDaddy.decode(ApiEnvelope.self, from: data)
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            throw BigDaddyAPIError(
                statusCode: http.statusCode, serverMessage: envelope?.message, retryAfterSeconds: retryAfter)
        }
    }

    private func sign(_ request: inout URLRequest, contentHash: String, at time: Date) {
        let url = request.url!
        let timestamp = String(Int(time.timeIntervalSince1970))
        let nonce = UUID().uuidString
        let pathWithQuery = url.path + (url.query.map { "?\($0)" } ?? "")
        let canonical = "\(request.httpMethod!)\n\(pathWithQuery)\n\(contentHash)\n\(timestamp)\n\(nonce)"
        let key = SymmetricKey(data: identity.secretHash.data(using: .utf8)!)
        let signature = HMAC<SHA256>.authenticationCode(for: canonical.data(using: .utf8)!, using: key).data.base64URLEncodedString()
        request.setValue(timestamp, forHTTPHeaderField: "X-Device-Timestamp")
        request.setValue(nonce, forHTTPHeaderField: "X-Device-Nonce")
        request.setValue(signature, forHTTPHeaderField: "X-Device-Signature")
    }

    /// 本机浏览器直达的 dashboard 绑定页：带上指纹与当前绑定码，/bind 页会自动预填，
    /// 家长在孩子电脑上登录后直接确认即可，不需要在两台电脑之间来回跑。
    func dashboardBindURL() -> URL {
        var components = URLComponents(
            url: dashboardBaseURL.appendingPathComponent("bind"), resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "fingerprint", value: identity.fingerprint),
            URLQueryItem(name: "token", value: bindToken ?? "")
        ]
        return components.url ?? dashboardBaseURL
    }

    func bindWithCode(_ code: String) async throws -> Bool {
        let body: [String: Any] = [
            "bindCode": code,
            "deviceFingerprint": identity.fingerprint
        ]
        let data = try await request(path: "/bigdaddy/client/bind-with-code", method: "POST", body: body, signed: false)
        // 只按信封里的业务码判定成败，不解析完整 DeviceResponse——那些字段客户端用不到，
        // 而它一旦解析失败会把已在后端提交成功的绑定误报成失败（传输错误由上面的 try 单独抛出）
        guard let envelope = try? JSONDecoder.bigDaddy.decode(ApiEnvelope.self, from: data) else {
            throw BigDaddyServerError(message: Localization.string(
                zh: "服务器响应无法解析，请稍后在家长中心确认绑定状态",
                en: "Unable to parse server response. Please check the binding status in the Parent Center."
            ))
        }
        if envelope.code == 200 {
            AuditLog.record("DEVICE_BOUND 本设备已在设备端确认后与家长账户建立守护关系")
            return true
        }
        if !envelope.message.isEmpty {
            throw BigDaddyServerError(message: envelope.message)
        }
        return false
    }

    private static var lockFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BigDaddy/runtime.lock")
    }

    /// 墓碑文件的串行化锁，以及"已退休"标记：进程走到正常结束（或强杀已确认上报）之后，
    /// 任何迟到的心跳都不许再把墓碑写回来——否则进程已经退出、磁盘上却留着一个活墓碑，
    /// 下次启动会凭空补报一次并不存在的异常终止。这不是假想的顺序：sendEventSync 只等
    /// 2.5 秒就返回去删墓碑，超时后那条心跳仍在后台跑着。
    private static let runtimeLockGuard = NSLock()
    private static var runtimeLockRetired = false
    /// 墓碑所在目录是否已经确认存在。只在 runtimeLockGuard 里读写。
    ///
    /// touchRuntimeLock 原先每次都无条件 createDirectory 一遍，而它由**每次心跳**调用，
    /// 心跳又由每次前台切换应用触发（startActivitySwitchTracking），且这一句刻意跑在
    /// 第一个 await 之前、也就是主线程上（原因见 sendHeartbeat 开头）。目录第一次建好
    /// 之后，后面每一次都是纯浪费的主线程 syscall。
    private static var runtimeLockDirectoryEnsured = false

    /// 把墓碑刷成"此刻仍然在线"。
    ///
    /// 每次心跳都刷，于是文件里记的是**上次运行最后一次还活着的时刻**，而不是上次运行的
    /// 启动时刻。只在启动时写一次的话，一台连开三天的机器被强杀后，补报上去的
    /// previousCrashAt 会指向三天前——家长端会看到"上次异常终止发生在三天前"，可那三天里
    /// 明明有连续的正常记录，自相矛盾，等于把这个信号变成噪音。
    ///
    /// 除了心跳，AppDelegate 里还有一个独立的 30 秒定时器专门刷它（见 refreshTombstone），
    /// 与心跳节奏解耦：空闲态心跳间隔长达 15 分钟，若只靠心跳刷新，被强杀时"最后确认在线"
    /// 的误差最长可能是 15 分钟；独立定时器把这个误差压到 30 秒左右，代价只是一次几十字节
    /// 的本地文件写入，不发任何网络请求。
    private func touchRuntimeLock() {
        Self.runtimeLockGuard.lock()
        defer { Self.runtimeLockGuard.unlock() }
        guard !Self.runtimeLockRetired else { return }
        let lock = Self.lockFileURL
        if !Self.runtimeLockDirectoryEnsured {
            try? FileManager.default.createDirectory(
                at: lock.deletingLastPathComponent(), withIntermediateDirectories: true)
            Self.runtimeLockDirectoryEnsured = true
        }
        do {
            try "\(trustedNow.timeIntervalSince1970)".data(using: .utf8)?.write(to: lock)
        } catch {
            // 写失败最可能的原因就是目录被人删了（清理工具、手动删 Application Support）。
            // 忘掉"目录已存在"这个记忆，下次调用会重新建——原实现每次都 createDirectory，
            // 自愈是它顺带具备的性质，缓存之后必须显式补回来，否则墓碑会永久停止刷新。
            Self.runtimeLockDirectoryEnsured = false
        }
    }

    /// 供 AppDelegate 里独立的墓碑刷新定时器调用（每 30 秒一次），把"最后确认在线"的
    /// 误差从心跳间隔（空闲态最长 15 分钟）压到这个定时器自己的周期。是 touchRuntimeLock
    /// 唯一的非 private 入口——心跳节奏之外还需要刷新墓碑的场景只有这一个。
    func refreshTombstone() {
        touchRuntimeLock()
    }

    /// 移除墓碑，并从此不再刷新它：本次运行已经如实报告过自己的结束（SHUTDOWN，或已确认
    /// 送达的 FORCE_KILL），下次启动不该再补报一次异常终止。
    private static func retireRuntimeLock() {
        runtimeLockGuard.lock()
        defer { runtimeLockGuard.unlock() }
        runtimeLockRetired = true
        try? FileManager.default.removeItem(at: lockFileURL)
    }

    /// Sparkle 装好新版本、即将结束本进程并重启本 App（见 AppDelegate 的
    /// updaterWillRelaunchApplication）。这次终止是我们自己促成的正常重启，退休墓碑，
    /// 免得下次启动被 prepareRuntime() 当成"上次异常终止"补报给家长。
    ///
    /// 只清墓碑、不发心跳：更新重启既不是走验证码的正常退出（SHUTDOWN），也不是被强制
    /// 关闭（FORCE_KILL），套用哪一个都是谎报。
    static func noteUpdateRestart() {
        notePlannedRelaunch()
    }

    /// 计划内重启（Sparkle、连续性模式把进程交给 launchd 托管）退休墓碑，避免下次
    /// 启动被当成异常终止补报。
    static func notePlannedRelaunch() {
        retireRuntimeLock()
    }

    /// 本次运行是否已经如实交代过自己的结束：验证码退出（sendShutdownSync）、Sparkle
    /// 更新重启、计划内重启/交接、系统关机都会先退休墓碑。applicationShouldTerminate
    /// 拿它区分"我们自己促成的退出"和外部发来的 quit，信号处理器拿它跳过 FORCE_KILL 误报。
    static var isRuntimeRetired: Bool {
        runtimeLockGuard.lock()
        defer { runtimeLockGuard.unlock() }
        return runtimeLockRetired
    }
}
