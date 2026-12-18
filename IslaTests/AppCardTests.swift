import Foundation
import XCTest

/// Tests for the read-only app-card reader (Isla/AppCard.swift).
///
/// The fixtures in Fixtures/ were written by APEX's own `AppCardJson.Serialize` (apex.card.json
/// as APEX publishes it), except extras.card.json, which adds fields and a kind a future
/// version might write. All of them are set around 2026-12-18 20:00 UTC.
final class AppCardTests: XCTestCase {
    /// The moment the fixtures describe.
    let now = AppCardDate.parse("2026-12-18T20:00:00Z")!

    private func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent("\(name).card.json")
        return try Data(contentsOf: url)
    }

    private func read(_ name: String) throws -> AppCardReading {
        AppCardReader.read(try fixture(name), expectedID: "apex")
    }

    private func readJSON(_ json: String) -> AppCardReading {
        AppCardReader.read(Data(json.utf8))
    }

    private func item(_ reading: AppCardReading, _ id: String) -> AppCard.Item? {
        reading.card?.items.first { $0.id == id }
    }

    // MARK: Fixtures from APEX

    func testCurrentCardWithNextSessionWeekMatchAndMilestone() throws {
        let r = try read("current")
        XCTAssertEqual(r.state(at: now), .current)
        let card = try XCTUnwrap(r.card)
        XCTAssertEqual(card.app.id, "apex")
        XCTAssertEqual(card.app.name, "Project APEX")
        XCTAssertEqual(card.items.map(\.id), ["week", "next", "match", "milestone"])
        XCTAssertEqual(card.items.map(\.knownKind), [.progress, .nextAction, .summary, .milestone])

        let week = try XCTUnwrap(item(r, "week"))
        XCTAssertEqual(week.title, "2h 0m / 5h 0m")
        XCTAssertEqual(AppCardFormat.fraction(week)!, 0.4, accuracy: 0.0001)
        XCTAssertEqual(week.unit, "min")

        let next = try XCTUnwrap(item(r, "next"))
        XCTAssertEqual(next.title, "Valorant · 30 min")
        XCTAssertEqual(next.detail, "Planned for today")
        XCTAssertEqual(next.actions.first?.label, "Start")

        let match = try XCTUnwrap(item(r, "match"))
        XCTAssertEqual(match.title, "VAL · Win 13–9 · 18/12/6", "\\u escapes written by .NET decode to the real characters")
        XCTAssertEqual(AppCardFormat.age(of: try XCTUnwrap(match.at), at: now), "3h ago")

        let milestone = try XCTUnwrap(item(r, "milestone"))
        XCTAssertEqual(milestone.title, "15+ kills vs Medium bots")
        XCTAssertEqual(AppCardFormat.age(of: try XCTUnwrap(milestone.at), at: now), "2d ago")

        XCTAssertEqual(card.actions.map(\.label), ["Open APEX", "Log match"])
    }

    func testDotNetTimesKeepTheirFraction() throws {
        let card = try XCTUnwrap(try read("current").card)
        // "2026-12-18T19:58:00.1234567+00:00", cut to milliseconds.
        XCTAssertEqual(card.generatedAt.timeIntervalSince(now), -120 + 0.123, accuracy: 0.001)
    }

    func testRunningTimerCountsOnFromElapsedAt() throws {
        let r = try read("timer")
        XCTAssertEqual(r.state(at: now), .current)
        let timer = try XCTUnwrap(item(r, "session"))
        XCTAssertEqual(timer.knownKind, .timer)
        XCTAssertTrue(timer.isRunning)
        XCTAssertEqual(timer.plannedSeconds, 1800)
        // 600 s as of 19:59:00.123, so about 659.9 s at 20:00.
        let elapsed = try XCTUnwrap(AppCardFormat.elapsed(timer, at: now, state: r.state(at: now)))
        XCTAssertEqual(elapsed, 659.877, accuracy: 0.001)
        XCTAssertEqual(AppCardFormat.clock(elapsed), "10:59")
        XCTAssertEqual(AppCardFormat.minutes(1800), "30m")
    }

    func testRunningCardBecomesStaleAfterItsThreeMinuteWindow() throws {
        let r = try read("timer")
        let later = now.addingTimeInterval(3 * 60)
        XCTAssertEqual(r.state(at: later), .stale)
        let timer = try XCTUnwrap(item(r, "session"))
        XCTAssertEqual(AppCardFormat.elapsed(timer, at: later, state: .stale), 600, "a stale timer is frozen, not extrapolated")
    }

    func testClosedCardKeepsItsDataAndAPausedTimerDoesNotMove() throws {
        let r = try read("closed")
        XCTAssertEqual(r.state(at: now), .closed)
        let timer = try XCTUnwrap(item(r, "session"))
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(AppCardFormat.elapsed(timer, at: now, state: .closed), 1500)
        XCTAssertEqual(AppCardFormat.clock(1500), "25:00")
        // Valid until the next midnight on CHALLENGER (05:00 UTC), stale after that.
        XCTAssertEqual(r.state(at: AppCardDate.parse("2026-12-19T05:00:01Z")!), .stale)
    }

    func testStaleCardIsLabelledStaleEvenThoughAppOpenWasTrue() throws {
        let r = try read("stale")
        XCTAssertEqual(r.card?.appOpen, true)
        XCTAssertEqual(r.state(at: now), .stale)
        let timer = try XCTUnwrap(item(r, "session"))
        XCTAssertEqual(AppCardFormat.elapsed(timer, at: now, state: .stale), 900)
        XCTAssertEqual(AppCardFormat.age(of: r.card!.generatedAt, at: now), "1h ago")
    }

    func testUnknownFieldsAndKindsAreTolerated() throws {
        let r = try read("extras")
        XCTAssertEqual(r.state(at: now), .current)
        let card = try XCTUnwrap(r.card)
        XCTAssertEqual(card.items.count, 3, "unknown kinds load")
        XCTAssertEqual(card.knownItems.map(\.id), ["week", "next"], "but only known kinds are drawn")
        XCTAssertNil(AppCardFormat.fraction(item(r, "week")!), "no bar without a positive target")
        XCTAssertTrue(card.actions.isEmpty)
    }

    // MARK: Unavailable

    func testInvalidCardsAreUnavailable() {
        let bad = [
            "",
            "not json",
            "[]",
            #"{"schema":"other","schemaVersion":1,"app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schemaVersion":1,"app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schema":"app-card","schemaVersion":0,"app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schema":"app-card","app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schema":"app-card","schemaVersion":"one","app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schema":"app-card","schemaVersion":1,"app":{"id":""},"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schema":"app-card","schemaVersion":1,"app":{"id":"  "},"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schema":"app-card","schemaVersion":1,"generatedAt":"2026-12-14T18:00:00Z"}"#,
            #"{"schema":"app-card","schemaVersion":1,"app":{"id":"x"}}"#,
            #"{"schema":"app-card","schemaVersion":1,"app":{"id":"x"},"generatedAt":"yesterday"}"#,
            #"{"schema":"app-card","schemaVersion":1,"app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z","items":[{"kind":"progress","value":"5"}]}"#,
            #"{"schema":"app-card","schemaVersion":1,"app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z","appOpen":"yes"}"#,
        ]
        for json in bad {
            XCTAssertEqual(readJSON(json).state(at: now), .unavailable(.invalid), json)
        }
    }

    func testNewerVersionSaysSo() {
        let r = readJSON(#"{"schema":"app-card","schemaVersion":2,"app":{"id":"x"},"generatedAt":"2026-12-14T18:00:00Z"}"#)
        XCTAssertEqual(r.state(at: now), .unavailable(.newerVersion(2)))
    }

    func testAnotherAppsCardIsRejected() throws {
        let data = try fixture("current")
        XCTAssertNotNil(AppCardReader.read(data, expectedID: "apex").card)
        XCTAssertEqual(AppCardReader.read(data, expectedID: "chess").state(at: now), .unavailable(.invalid))
    }

    func testMissingValidUntilIsStaleAndMissingAppOpenIsClosed() {
        let noUntil = readJSON(#"{"schema":"app-card","schemaVersion":1,"app":{"id":"x"},"generatedAt":"2026-12-18T19:00:00Z","appOpen":true}"#)
        XCTAssertEqual(noUntil.state(at: now), .stale)
        let noOpen = readJSON(#"{"schema":"app-card","schemaVersion":1,"app":{"id":"x"},"generatedAt":"2026-12-18T19:00:00Z","validUntil":"2026-12-18T21:00:00Z"}"#)
        XCTAssertEqual(noOpen.state(at: now), .closed)
    }

    func testOversizedCardIsUnreadable() {
        let padding = String(repeating: " ", count: AppCardReader.maxBytes)
        let json = #"{"schema":"app-card","schemaVersion":1,"app":{"id":"x"},"generatedAt":"2026-12-18T19:00:00Z"}"# + padding
        XCTAssertEqual(readJSON(json).state(at: now), .unavailable(.unreadable))
    }

    // MARK: Files

    func testReadsTheCardFileFromAFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("isla-cards-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        XCTAssertEqual(AppCardReader.read(source: .apex, in: folder).state(at: now), .unavailable(.missing))

        try fixture("timer").write(to: folder.appendingPathComponent("apex.card.json"))
        XCTAssertEqual(AppCardReader.read(source: .apex, in: folder).state(at: now), .current)

        try Data("{".utf8).write(to: folder.appendingPathComponent("apex.card.json"))
        XCTAssertEqual(AppCardReader.read(source: .apex, in: folder).state(at: now), .unavailable(.invalid))
    }

    func testReadingNeverChangesTheCardFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("isla-cards-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("apex.card.json")
        let original = try fixture("current")
        try original.write(to: url)
        _ = AppCardReader.read(source: .apex, in: folder)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["apex.card.json"])
    }

    func testSourceIdsCannotLeaveTheFolder() {
        XCTAssertTrue(AppCardSource.isValidID("apex"))
        XCTAssertTrue(AppCardSource.isValidID("chess-2"))
        for id in ["", "../apex", "APEX", "a/b", "a.b", String(repeating: "a", count: 65)] {
            XCTAssertFalse(AppCardSource.isValidID(id), id)
        }
        let evil = AppCardSource(id: "../x", name: "x", symbol: "x", device: nil, actionsAvailable: false)
        XCTAssertEqual(AppCardReader.read(source: evil, in: FileManager.default.temporaryDirectory).state(at: now), .unavailable(.invalid))
    }

    // MARK: Actions

    func testApexActionsStayUnavailableOnTheMac() {
        XCTAssertFalse(AppCardSource.apex.actionsAvailable)
        XCTAssertEqual(AppCardSource.apex.device, "CHALLENGER")
        XCTAssertNotNil(AppCardSource.apex.actionsUnavailableReason)
    }

    // MARK: Formatting

    func testFormatting() {
        XCTAssertEqual(AppCardFormat.clock(0), "0:00")
        XCTAssertEqual(AppCardFormat.clock(-5), "0:00")
        XCTAssertEqual(AppCardFormat.clock(3729), "1:02:09")
        XCTAssertEqual(AppCardFormat.minutes(5400), "1h 30m")
        XCTAssertEqual(AppCardFormat.minutes(3600), "1h")
        XCTAssertEqual(AppCardFormat.age(of: now.addingTimeInterval(-30), at: now), "just now")
        XCTAssertEqual(AppCardFormat.age(of: now.addingTimeInterval(-300), at: now), "5m ago")
        var over = AppCard.Item()
        over.value = 420; over.target = 300
        XCTAssertEqual(AppCardFormat.fraction(over), 1)
    }

    func testDateParsing() {
        XCTAssertNotNil(AppCardDate.parse("2026-12-18T19:58:00Z"))
        XCTAssertNotNil(AppCardDate.parse("2026-12-18T19:58:00+00:00"))
        XCTAssertNotNil(AppCardDate.parse("2026-12-18T14:58:00.5-05:00"))
        XCTAssertEqual(AppCardDate.parse("2026-12-18T14:58:00-05:00"), AppCardDate.parse("2026-12-18T19:58:00Z"))
        XCTAssertNil(AppCardDate.parse("2026-12-18"))
        XCTAssertNil(AppCardDate.parse("2026-12-18T19:58:00.Z"))
        XCTAssertNil(AppCardDate.parse("soon"))
    }
}
