import XCTest

@testable import LimitsCore

final class UsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private func data(_ string: String) -> Data { Data(string.utf8) }

    func testWeeklyPrimaryIsNotMislabeledFiveHours() throws {
        let snapshot = try UsageParser.codex(
            data(
                #"{"rateLimits":{"primary":{"usedPercent":84,"windowDurationMins":10080,"resetsAt":2000},"secondary":null}}"#
            ), now: now)
        let window = try XCTUnwrap(snapshot.headline(at: now))
        XCTAssertEqual(window.title, "Неделя")
        XCTAssertEqual(window.remaining, 16)
    }
    func testMultiBucketWinsAndKeepsSparkIndependent() throws {
        let snapshot = try UsageParser.codex(
            data(
                #"{"rateLimits":{"primary":{"usedPercent":99}},"rateLimitsByLimitId":{"codex_bengalfox":{"limitName":"Spark","primary":{"usedPercent":0,"windowDurationMins":300}},"codex":{"primary":{"usedPercent":85,"windowDurationMins":10080}}}}"#
            ), now: now)
        XCTAssertEqual(snapshot.groups.first?.id, "codex")
        XCTAssertEqual(snapshot.headline(at: now)?.remaining, 15)
        XCTAssertEqual(snapshot.headline(groupID: "codex_bengalfox", at: now)?.remaining, 100)
    }
    func testMostConstrainedPeriodIsHeadline() throws {
        let snapshot = try UsageParser.codex(
            data(
                #"{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300},"secondary":{"usedPercent":93,"windowDurationMins":10080}}}"#
            ), now: now)
        XCTAssertEqual(snapshot.headline(at: now)?.remaining, 7)
    }
    func testMissingPercentDoesNotBecomeOneHundred() throws {
        XCTAssertThrowsError(
            try UsageParser.codex(
                data(#"{"rateLimits":{"primary":{"usedPercent":null},"secondary":null}}"#)))
        XCTAssertThrowsError(
            try UsageParser.claude(
                data(#"{"five_hour":null,"seven_day":{"resets_at":null}}"#), source: "test"))
    }
    func testBooleanIsNotAUsagePercentage() throws {
        XCTAssertThrowsError(
            try UsageParser.codex(data(#"{"rateLimits":{"primary":{"usedPercent":true}}}"#)))
    }
    func testClaudePercentScaleAndModelWindows() throws {
        let snapshot = try UsageParser.claude(
            data(
                #"{"five_hour":{"utilization":0.5,"resets_at":"2027-01-01T12:00:00.000Z"},"seven_day":{"utilization":22.0,"resets_at":"2027-01-05T12:00:00Z"},"seven_day_sonnet":{"utilization":90,"resets_at":null},"extra_usage":{"is_enabled":true,"utilization":99}}"#
            ), source: "test", now: now)
        XCTAssertEqual(snapshot.groups.count, 2)
        XCTAssertEqual(snapshot.groups[0].windows[0].remaining, 99.5)
        XCTAssertNotNil(snapshot.groups[0].windows[0].resetsAt)
        XCTAssertNotNil(snapshot.groups[0].windows[1].resetsAt)
        XCTAssertEqual(snapshot.headline(at: now)?.remaining, 78)
        XCTAssertEqual(snapshot.groups[1].title, "Sonnet")
    }
    func testExpiredWindowCannotClaimNewQuota() {
        let window = UsageWindow(id: "w", title: "5 ч", usedPercent: 100, resetsAt: now)
        let snapshot = UsageSnapshot(
            provider: "codex", groups: [.init(id: "codex", title: "Codex", windows: [window])],
            source: "test")
        XCTAssertNil(snapshot.headline(at: now))
        XCTAssertEqual(window.remaining, 0)
    }
    func testClampsOutOfRangeAndDoesNotRoundTinyQuotaToZero() {
        XCTAssertEqual(UsageWindow(id: "a", title: "a", usedPercent: 101).remaining, 0)
        XCTAssertEqual(UsageWindow(id: "a", title: "a", usedPercent: -5).remaining, 100)
        XCTAssertEqual(UsageWindow(id: "a", title: "a", usedPercent: 99.5).percentageText, "<1%")
    }
    func testCacheBecomesStaleAndRoundTrips() throws {
        let snapshot = UsageSnapshot(provider: "claude", groups: [], fetchedAt: now, source: "test")
        XCTAssertFalse(snapshot.isStale(at: now.addingTimeInterval(500), interval: 300))
        XCTAssertTrue(snapshot.isStale(at: now.addingTimeInterval(800), interval: 300))
        XCTAssertEqual(
            try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot)),
            snapshot)
    }
    func testMalformedJSONFails() {
        XCTAssertThrowsError(try UsageParser.codex(data("not json")))
        XCTAssertThrowsError(try UsageParser.claude(data("[]"), source: "test"))
        XCTAssertThrowsError(try UsageParser.antigravity(data("not json")))
    }
    func testAntigravityPoolsOrderAndDisabledBucket() throws {
        let json = #"""
            {
              "status": "SUCCESS",
              "command": {
                "name": "usage",
                "data": {
                  "groups": [
                    {
                      "name": "Gemini Models",
                      "buckets": [
                        {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.728, "reset_time": "2026-12-13T00:28:35Z"},
                        {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.0, "reset_time": "2026-12-06T05:28:35Z"}
                      ]
                    },
                    {
                      "name": "Claude and GPT models",
                      "buckets": [
                        {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.0, "reset_time": "2026-12-11T04:27:43Z"},
                        {"id": "3p-5h", "window": "5h", "disabled": true, "remaining_fraction": 0.307}
                      ]
                    }
                  ]
                }
              }
            }
            """#
        let snapshot = try UsageParser.antigravity(data(json), now: now)
        XCTAssertEqual(snapshot.provider, "antigravity")
        XCTAssertEqual(snapshot.groups.map(\.id), ["gemini", "claude-gpt"])
        XCTAssertEqual(snapshot.groups[0].windows.map(\.id), ["five_hour", "seven_day"])
        XCTAssertEqual(snapshot.groups[0].windows[0].remaining, 0, accuracy: 0.01)
        XCTAssertEqual(snapshot.groups[0].windows[1].remaining, 72.8, accuracy: 0.01)
        XCTAssertEqual(snapshot.groups[1].windows.map(\.id), ["seven_day"])
        XCTAssertEqual(snapshot.headline(groupID: "gemini", at: now)?.remaining, 0)
    }
    func testCodexKeepsFiveHourWindowOnPlusAndHidesOnPro() throws {
        let plus = try UsageParser.codex(
            data(
                #"{"rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300,"resetsAt":2000},"secondary":{"usedPercent":45,"windowDurationMins":10080,"resetsAt":5000}}}"#
            ), now: now
        ).forDisplay()
        XCTAssertEqual(plus.groups[0].windows.map(\.durationMinutes), [300, 10080])
        XCTAssertEqual(plus.groups[0].windows.map(\.remaining), [80, 55])

        let pro = try UsageParser.codex(
            data(
                #"{"rateLimits":{"planType":"pro","primary":{"usedPercent":2,"windowDurationMins":300,"resetsAt":2000},"secondary":{"usedPercent":26,"windowDurationMins":10080,"resetsAt":5000}}}"#
            ), now: now
        ).forDisplay()
        XCTAssertEqual(pro.groups[0].windows.map(\.durationMinutes), [10080])
    }
}
