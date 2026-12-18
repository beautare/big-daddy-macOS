import XCTest
@testable import BigDaddy

final class TrustedClockTests: XCTestCase {
    private let monday = Date(timeIntervalSince1970: 1791194400) // 2026-10-05 18:00 Asia/Shanghai，开放时段 18:00–20:00
    private let boot = "BOOT-A"
    private var reference: TrustedTimeReference {
        TrustedTimeReference(serverEpochMillis: Int64(monday.timeIntervalSince1970 * 1000), monotonicNanos: 1_000_000_000, bootSessionId: boot)
    }

    private func seconds(_ value: Double) -> UInt64 { UInt64(value * 1_000_000_000) }

    func testSameBootIgnoresWallClockEntirely() {
        let twoHoursLater = TrustedClock.now(reference: reference, wall: .distantPast,
                                             monotonic: seconds(1 + 7200), bootSessionId: boot)
        XCTAssertEqual(twoHoursLater, monday.addingTimeInterval(7200))
    }

    func testAfterRebootFallsBackToWallButNeverBeforeLastServerTime() {
        let rewound = monday.addingTimeInterval(-3600)
        XCTAssertEqual(TrustedClock.now(reference: reference, wall: rewound, monotonic: seconds(5), bootSessionId: "BOOT-B"), monday)
        let later = monday.addingTimeInterval(600)
        XCTAssertEqual(TrustedClock.now(reference: reference, wall: later, monotonic: seconds(5), bootSessionId: "BOOT-B"), later)
        XCTAssertEqual(TrustedClock.now(reference: nil, wall: rewound), rewound)
    }

    func testReferenceIsReplacedOnlyOnNewBootOrServerCorrection() {
        let steady = TrustedTimeReference(serverEpochMillis: reference.serverEpochMillis + 600_000,
                                          monotonicNanos: seconds(1 + 600), bootSessionId: boot)
        XCTAssertFalse(steady.supersedes(reference))
        let corrected = TrustedTimeReference(serverEpochMillis: reference.serverEpochMillis + 700_000,
                                             monotonicNanos: seconds(1 + 600), bootSessionId: boot)
        XCTAssertTrue(corrected.supersedes(reference))
        let rebooted = TrustedTimeReference(serverEpochMillis: reference.serverEpochMillis, monotonicNanos: seconds(1), bootSessionId: "BOOT-B")
        XCTAssertTrue(rebooted.supersedes(reference))
        XCTAssertTrue(reference.supersedes(nil))
    }

    func testReferenceSurvivesPolicyTransport() throws {
        let policy = WebFilterPolicySnapshot(configuration: WebFilterConfiguration(enabled: true), isDeviceBound: true,
                                             appliedAt: monday, timeReference: reference)
        let decoded = WebFilterPolicyTransport.policy(from: try WebFilterPolicyTransport.vendorConfiguration(for: policy))
        XCTAssertEqual(decoded?.timeReference, reference)
        XCTAssertEqual(decoded, policy)
    }

    func testMostSpecificAgreementRuleDecidesThePlan() {
        let evening = WeeklyAccessPlan(id: "evening", name: "晚上", enabled: true, timeZone: "Asia/Shanghai",
                                       windows: [WeeklyAccessWindow(daysOfWeek: [1], startMinute: 1080, endMinute: 1200)])
        let weekend = WeeklyAccessPlan(id: "weekend", name: "周末", enabled: true, timeZone: "Asia/Shanghai",
                                       windows: [WeeklyAccessWindow(daysOfWeek: [6, 7], startMinute: 0, endMinute: 1440)])
        let policy = WebFilterPolicySnapshot(configuration: WebFilterConfiguration(
            enabled: true, blockedDomains: [
                WebFilterRule(domain: "youtube.com", includeSubdomains: true, category: "ENTERTAINMENT", weeklyPlanId: weekend.id),
                WebFilterRule(domain: "music.youtube.com", includeSubdomains: true, category: "ENTERTAINMENT", weeklyPlanId: evening.id),
            ], weeklyPlans: [evening, weekend]), isDeviceBound: true, appliedAt: monday)
        XCTAssertFalse(policy.blocks(hostname: "music.youtube.com", at: monday))
        XCTAssertTrue(policy.blocks(hostname: "www.youtube.com", at: monday))
    }
}
