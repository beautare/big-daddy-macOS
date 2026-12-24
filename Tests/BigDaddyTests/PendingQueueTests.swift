import XCTest
@testable import BigDaddy

/// 补发队列的内存镜像（PendingQueue.cache）的行为约束。
///
/// 这套测试存在的理由：镜像是一次纯性能改造引入的（原先每个入口都整份读盘 + AES-GCM
/// 解密 + 每行 JSON/ISO8601 解析，补发排空因此是 O(n²)），而它护着的是**断网期间攒下的
/// 记录**——镜像和磁盘一旦分叉，代价是家长永远看不到的一段时间线，或者同一批记录被重复
/// 补报。所以这里的每条断言都跨一次 resetForTesting()（= 模拟进程重启后重新读盘），
/// 光测内存里自洽是不够的。
final class PendingQueueTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingQueueTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        PendingQueue.testFileURLOverride = directory.appendingPathComponent("pending-heartbeats.jsonl")
        PendingQueue.trustedNow = { Date() }
        PendingQueue.resetForTesting()
    }

    override func tearDownWithError() throws {
        PendingQueue.testFileURLOverride = nil
        PendingQueue.trustedNow = { nil }
        PendingQueue.resetForTesting()
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    func testEnqueueThenDepthCountsEntries() {
        XCTAssertEqual(PendingQueue.depth, 0)

        PendingQueue.enqueue(body(event: "A"))
        PendingQueue.enqueue(body(event: "B"))

        XCTAssertEqual(PendingQueue.depth, 2)
    }

    /// 镜像必须是磁盘的忠实副本：重启（resetForTesting）之后条数和内容都不能变。
    func testEntriesSurviveReload() {
        PendingQueue.enqueue(body(event: "A"))
        PendingQueue.enqueue(body(event: "B"))

        PendingQueue.resetForTesting()

        XCTAssertEqual(PendingQueue.depth, 2)
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["A", "B"])
    }

    /// 补发的顺序契约：peekOldestEntry 给最老的，remove(id:) 摘掉的必须正是刚补发成功的那条。
    func testPeekOldestReturnsOldestAndRemoveDropsIt() {
        PendingQueue.enqueue(body(event: "A"))
        PendingQueue.enqueue(body(event: "B"))
        PendingQueue.enqueue(body(event: "C"))

        let peeked = PendingQueue.peekOldestEntry()
        XCTAssertEqual(peeked?.body["eventType"] as? String, "A")

        PendingQueue.remove(id: peeked!.id)

        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 1)), ["B"])
        XCTAssertEqual(PendingQueue.depth, 2)
    }

    /// 摘除必须**真的落盘**，不能只在内存里消失——否则崩溃重启后这批记录会被重复补报。
    /// 这是内存镜像最危险的失败模式，单独钉一条。
    func testRemoveIsPersisted() {
        PendingQueue.enqueue(body(event: "A"))
        PendingQueue.enqueue(body(event: "B"))
        PendingQueue.remove(id: PendingQueue.peekOldestEntry()!.id)

        PendingQueue.resetForTesting()

        XCTAssertEqual(PendingQueue.depth, 1)
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["B"])
    }

    /// 超出 24 小时保留窗口的条目按龄丢弃，且判龄依据是 body 里的 reportedAt
    /// （镜像在加载时把它解析好，此后裁剪只比较 Date）。
    func testEntriesOlderThanRetentionWindowArePruned() {
        PendingQueue.enqueue(body(event: "OLD", reportedAt: Date(timeIntervalSinceNow: -25 * 60 * 60)))
        PendingQueue.enqueue(body(event: "FRESH"))

        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["FRESH"])

        PendingQueue.resetForTesting()

        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["FRESH"],
                       "重新读盘之后裁剪结果必须一致，不能因为镜像重建就把过期条目放回来")
    }

    /// 还没联上过服务端就不知道真实时间：断网时把系统时间往后拨，不能把积压的记录裁光。
    func testNothingIsPrunedUntilTheRealTimeIsKnown() {
        PendingQueue.trustedNow = { nil }
        PendingQueue.enqueue(body(event: "OLD", reportedAt: Date(timeIntervalSinceNow: -25 * 60 * 60)))
        PendingQueue.enqueue(body(event: "FRESH"))
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["OLD", "FRESH"])

        PendingQueue.trustedNow = { Date() }
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["FRESH"], "知道真实时间后照常按 24 小时裁剪")
    }

    /// 回归测试：补发请求在途时队首 A 跨过 24 小时保留期被裁掉，确认 A 送达时
    /// 绝不能把还没发出去的 B 一起删掉。此前按位置 removeFirst(1)，裁剪后删的是新队首 B，
    /// 剩余条数变成 0。
    func testRemoveDoesNotDropNextEntryWhenSentEntryExpiresInFlight() throws {
        PendingQueue.enqueue(body(event: "A", reportedAt: Date(timeIntervalSinceNow: -24 * 60 * 60 + 2)))
        PendingQueue.enqueue(body(event: "B"))

        let peeked = try XCTUnwrap(PendingQueue.peekOldestEntry())
        XCTAssertEqual(peeked.body["eventType"] as? String, "A")

        Thread.sleep(forTimeInterval: 3.0)   // reportedAt 序列化不带小数秒，留足余量；模拟请求在途期间 A 过期

        XCTAssertTrue(PendingQueue.remove(id: peeked.id))
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["B"])

        PendingQueue.resetForTesting()
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["B"])
    }

    /// 回归测试：A 在途期间，追加 B 落盘失败。此前写失败会清空镜像、重新读盘给 A 分配新 id，
    /// 确认 A 时 remove(id:) 找不到旧 id 却返回成功，A 留在队首被重复补发。
    func testRemoveStillMatchesInFlightEntryAfterFailedEnqueue() throws {
        PendingQueue.enqueue(body(event: "A"))
        let peeked = try XCTUnwrap(PendingQueue.peekOldestEntry())

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        PendingQueue.enqueue(body(event: "B"))   // 原子写失败，B 没能入队
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        XCTAssertTrue(PendingQueue.remove(id: peeked.id))
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), [], "A 已确认送达，不该还留在队首")

        PendingQueue.resetForTesting()
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), [], "磁盘上的 A 也必须真的被摘掉")
    }

    /// 解析不出 reportedAt 的条目**永不过期**：宁可多补一条，不要静默丢。
    func testEntryWithoutParsableTimestampIsKept() {
        PendingQueue.enqueue(["eventType": "NO_TIMESTAMP"])

        XCTAssertEqual(PendingQueue.depth, 1)

        PendingQueue.resetForTesting()

        XCTAssertEqual(PendingQueue.depth, 1)
    }

    /// 回归测试：磁盘持续写不进去（磁盘满/权限问题）时，remove(id:) 必须如实报告失败，
    /// 且磁盘上的队首**没有**被真的摘掉。
    ///
    /// 这条钉的是一个真实发生过的 bug：removeFirst 曾经不管落盘成不成功都直接返回，
    /// drainPendingQueue 因此会把这条"其实还在磁盘上"的记录当成新的队首重新读到、
    /// 再发一次——服务端确认成功、摘除又落盘失败、再读到同一条——每隔几秒重复上报
    /// 同一条记录，没有自然终止条件。用只读目录模拟持续写失败：只要 remove(id:)
    /// 老实报告 false，调用方（drainPendingQueue）就会跟网络失败一视同仁地退避，
    /// 不会陷入这个循环。
    func testRemoveReportsFailureAndLeavesDiskUntouchedWhenPersistFails() throws {
        PendingQueue.enqueue(body(event: "A"))
        PendingQueue.enqueue(body(event: "B"))
        let peeked = try XCTUnwrap(PendingQueue.peekOldestEntry())

        // 去掉目录的写权限：atomic write 需要在同目录建临时文件再 rename，
        // 目录只读时这一步必然失败——不依赖某个具体系统调用报错方式，是最贴近
        // 真实"磁盘满/权限被收回"场景的模拟方式。
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let removed = PendingQueue.remove(id: peeked.id)
        // 无论测试本身通过与否，都要把权限改回来，否则 tearDown 删不掉这个目录。
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        XCTAssertFalse(removed, "落盘失败时 remove(id:) 必须报告 false，不能假装摘除已经生效")

        // 重新读盘（模拟下一次访问）：A 必须还在队首，没有被真的摘掉。
        PendingQueue.resetForTesting()
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["A", "B"],
                       "磁盘写失败时，磁盘上的内容不该发生变化")
    }

    func testClearRemovesFileAndResetsMemory() {
        PendingQueue.enqueue(body(event: "A"))
        PendingQueue.enqueue(body(event: "B"))
        XCTAssertEqual(PendingQueue.depth, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: PendingQueue.queueFileURL.path))

        PendingQueue.clear()

        XCTAssertEqual(PendingQueue.depth, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: PendingQueue.queueFileURL.path))

        // 重新读盘（模拟重启），确认磁盘文件也是空的
        PendingQueue.resetForTesting()
        XCTAssertEqual(PendingQueue.depth, 0)
    }

    func testSummaryClassifiesSecurityPowerAndRoutineTiers() throws {
        let t1 = Date(timeIntervalSinceNow: -3600)
        let t2 = Date(timeIntervalSinceNow: -1800)
        let t3 = Date(timeIntervalSinceNow: -900)
        let t4 = Date(timeIntervalSinceNow: -300)

        PendingQueue.enqueue(body(event: "HEARTBEAT", reportedAt: t1))
        PendingQueue.enqueue(body(event: "FORCE_KILL", reportedAt: t2))
        PendingQueue.enqueue(body(
            event: "START",
            reportedAt: t3,
            previousCrashAt: t2,
            survivedGap: true
        ))
        PendingQueue.enqueue(body(event: "SLEEP", reportedAt: t4))

        let summary = try XCTUnwrap(PendingQueue.summary())
        XCTAssertEqual(summary.totalCount, 4)
        XCTAssertEqual(summary.routineCount, 1)
        XCTAssertEqual(summary.securityCount, 2)
        XCTAssertEqual(summary.powerCount, 1)

        // excludingEntryID 排掉队首那条在途常规心跳后，常规条数归零，其余保持不变
        let first = try XCTUnwrap(PendingQueue.peekOldestEntry())
        let afterFirst = try XCTUnwrap(PendingQueue.summary(excludingEntryID: first.id))
        XCTAssertEqual(afterFirst.totalCount, 3)
        XCTAssertEqual(afterFirst.routineCount, 0)
        XCTAssertEqual(afterFirst.securityCount, 2)
        XCTAssertEqual(afterFirst.powerCount, 1)
    }

    func testDiscardRoutineEntriesKeepsSecurityPowerAndNewerEntriesAcrossReload() throws {
        let base = Date()
        let t1 = base.addingTimeInterval(-3600)
        let t2 = base.addingTimeInterval(-3000)
        let t3 = base.addingTimeInterval(-2400)
        let t4 = base.addingTimeInterval(-1800)
        let cutoff = base.addingTimeInterval(-1200)
        let afterCutoff = base.addingTimeInterval(-600)

        PendingQueue.enqueue(body(event: "HEARTBEAT", reportedAt: t1))
        PendingQueue.enqueue(body(event: "FORCE_KILL", reportedAt: t2))
        PendingQueue.enqueue(body(event: "APP_SWITCH", reportedAt: t3))
        PendingQueue.enqueue(body(event: "SYSTEM_SHUTDOWN", reportedAt: t4))
        PendingQueue.enqueue(body(event: "HEARTBEAT", reportedAt: afterCutoff))

        let result = try XCTUnwrap(PendingQueue.discardRoutineEntries(onOrBefore: cutoff))
        XCTAssertEqual(result.droppedCount, 2)
        XCTAssertEqual(result.keptSecurityCount, 1)
        XCTAssertEqual(result.keptPowerCount, 1)
        XCTAssertEqual(result.remainingDepth, 3)
        XCTAssertEqual(result.preservedEvents.map(\.actionType), ["FORCE_KILL", "SYSTEM_SHUTDOWN"])

        // 重启重新读盘后，被摘除的常规记录不能复活，安全事件、关机边界与水位线之后的新心跳必须完整保留
        PendingQueue.resetForTesting()
        XCTAssertEqual(PendingQueue.depth, 3)
        XCTAssertEqual(
            eventNames(PendingQueue.peekOldest(limit: 10)),
            ["FORCE_KILL", "SYSTEM_SHUTDOWN", "HEARTBEAT"]
        )
    }

    func testDiscardRoutineEntriesReturnsNilAndLeavesDiskUntouchedWhenPersistFails() throws {
        let t1 = Date(timeIntervalSinceNow: -1200)
        let t2 = Date(timeIntervalSinceNow: -600)
        PendingQueue.enqueue(body(event: "HEARTBEAT", reportedAt: t1))
        PendingQueue.enqueue(body(event: "FORCE_KILL", reportedAt: t2))

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let result = PendingQueue.discardRoutineEntries(onOrBefore: Date())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        XCTAssertNil(result, "磁盘写失败时不能返回成功结果去误触发服务端回执")
        PendingQueue.resetForTesting()
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 10)), ["HEARTBEAT", "FORCE_KILL"])
    }

    func testOnlyServerRoutineWhitelistIsDiscardedOtherEventTypesAreKept() throws {
        let base = Date()
        let cutoff = base.addingTimeInterval(-60)
        let routine = ["HEARTBEAT", "APP_SWITCH", "IDLE", "RESUME", "SCREEN_LOCK", "SCREEN_UNLOCK"]
        let kept = ["COMMAND_ACK", "CONFIG_UPDATED", "SOME_FUTURE_EVENT"]
        for (index, event) in (routine + kept).enumerated() {
            PendingQueue.enqueue(body(event: event, reportedAt: base.addingTimeInterval(-3600 + Double(index))))
        }

        let result = try XCTUnwrap(PendingQueue.discardRoutineEntries(onOrBefore: cutoff))
        XCTAssertEqual(result.droppedCount, routine.count)
        XCTAssertEqual(eventNames(PendingQueue.peekOldest(limit: 20)), kept)
    }

    private func body(
        event: String,
        reportedAt: Date = Date(),
        previousCrashAt: Date? = nil,
        survivedGap: Bool? = nil
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "eventType": event,
            "reportedAt": BigDaddyDateFormatter.iso8601.string(from: reportedAt)
        ]
        if let previousCrashAt {
            payload["previousCrashAt"] = BigDaddyDateFormatter.iso8601.string(from: previousCrashAt)
        }
        if let survivedGap {
            payload["metadata"] = ["filterExtensionSurvivedGap": survivedGap]
        }
        return payload
    }

    private func eventNames(_ bodies: [[String: Any]]) -> [String] {
        bodies.compactMap { $0["eventType"] as? String }
    }
}
