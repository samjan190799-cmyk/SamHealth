import XCTest
#if os(watchOS)
@testable import FormaWatch
#endif

// Данные компликаций: доли цели, сутки, передача между телефоном и часами, общий контейнер.
// Файл запускается дважды, как и остальные тесты логики часов: в симуляторе Apple Watch и в iOS-наборе FormaTests.
// Сами виджеты на циферблате эти тесты не проверяют: для них нужны настоящие часы.

final class FormaWatchSnapshotTests: XCTestCase {

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func snapshot(steps: Int = 5_000, stepGoal: Int = 10_000, calories: Double = 250, caloriesGoal: Double = 500,
                          water: Double = 1_000, waterGoal: Double = 2_500, updatedAt: Date = Date(),
                          distance: Double? = nil) -> FormaWatchSnapshot {
        FormaWatchSnapshot(steps: steps, stepGoal: stepGoal, activeCalories: calories, activeCaloriesGoal: caloriesGoal,
                           waterMl: water, waterGoalMl: waterGoal, updatedAt: updatedAt, distanceKm: distance)
    }

    // MARK: Доли цели

    func testProgressIsAFractionOfTheGoal() {
        let value = snapshot(steps: 2_500, stepGoal: 10_000, calories: 100, caloriesGoal: 400, water: 500, waterGoal: 2_000)
        XCTAssertEqual(value.stepsProgress, 0.25, accuracy: 0.0001)
        XCTAssertEqual(value.caloriesProgress, 0.25, accuracy: 0.0001)
        XCTAssertEqual(value.waterProgress, 0.25, accuracy: 0.0001)
    }

    func testProgressNeverLeavesZeroToOne() {
        XCTAssertEqual(snapshot(steps: 25_000, stepGoal: 10_000).stepsProgress, 1)
        XCTAssertEqual(snapshot(steps: -5, stepGoal: 10_000).stepsProgress, 0)
    }

    func testZeroGoalGivesZeroProgressInsteadOfDividingByZero() {
        XCTAssertEqual(snapshot(steps: 500, stepGoal: 0).stepsProgress, 0)
        XCTAssertEqual(snapshot(water: 500, waterGoal: -1).waterProgress, 0)
    }

    // MARK: Сутки

    func testYesterdaysCountersAreResetButGoalsStay() {
        let yesterday = utc.date(from: DateComponents(year: 2026, month: 11, day: 12, hour: 21))!
        let now = utc.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 8))!
        let result = snapshot(updatedAt: yesterday).forToday(now: now, calendar: utc)
        XCTAssertEqual(result.steps, 0)
        XCTAssertEqual(result.activeCalories, 0)
        XCTAssertEqual(result.waterMl, 0)
        XCTAssertEqual(result.stepGoal, 10_000)
        XCTAssertEqual(result.waterGoalMl, 2_500)
    }

    func testTodaysCountersAreKept() {
        let morning = utc.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 7))!
        let evening = utc.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 22))!
        let original = snapshot(updatedAt: morning)
        XCTAssertEqual(original.forToday(now: evening, calendar: utc), original)
    }

    func testEmptySnapshotShowsZerosWithDefaultGoals() {
        let result = FormaWatchSnapshot.empty.forToday()
        XCTAssertEqual(result.steps, 0)
        XCTAssertEqual(result.waterMl, 0)
        XCTAssertGreaterThan(result.stepGoal, 0)
        XCTAssertGreaterThan(result.waterGoalMl, 0)
    }

    // MARK: Передача телефон → часы

    func testPayloadSurvivesTheTripBetweenPhoneAndWatch() throws {
        let original = snapshot(steps: 6_840, calories: 385.5, water: 1_750, updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let restored = try XCTUnwrap(FormaWatchSnapshot(payload: original.payload))
        XCTAssertEqual(restored, original)
    }

    func testPayloadUsesOnlyPropertyListTypes() {
        // WatchConnectivity отвергает любой другой тип: Date, Optional и свои структуры
        for (key, value) in snapshot().payload {
            XCTAssertTrue(value is String || value is NSNumber, "Ключ \(key) должен быть строкой или числом")
        }
    }

    func testForeignOrIncompletePayloadIsRejected() {
        XCTAssertNil(FormaWatchSnapshot(payload: [:]))
        XCTAssertNil(FormaWatchSnapshot(payload: ["command": "sync_workout"]))
        var incomplete = snapshot().payload
        incomplete.removeValue(forKey: "waterMl")
        XCTAssertNil(FormaWatchSnapshot(payload: incomplete))
    }

    func testDistanceTravelsWithThePayloadAndStaysOptional() throws {
        let walked = snapshot(updatedAt: Date(timeIntervalSince1970: 1_800_000_000), distance: 8.66)
        XCTAssertEqual(try XCTUnwrap(FormaWatchSnapshot(payload: walked.payload)), walked)

        // Сообщение без дистанции (телефон старой версии) читается, дистанция просто неизвестна
        let unknown = snapshot(updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(unknown.payload["distanceKm"])
        XCTAssertNil(try XCTUnwrap(FormaWatchSnapshot(payload: unknown.payload)).distanceKm)
    }

    func testYesterdaysDistanceIsResetToo() {
        let yesterday = utc.date(from: DateComponents(year: 2026, month: 11, day: 12, hour: 21))!
        let now = utc.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 8))!
        XCTAssertEqual(snapshot(updatedAt: yesterday, distance: 7.2).forToday(now: now, calendar: utc).distanceKm, 0)
        XCTAssertNil(snapshot(updatedAt: yesterday).forToday(now: now, calendar: utc).distanceKm)
    }

    func testSnapshotSavedBeforeDistanceExistedStillLoads() throws {
        // Снимок, записанный сборкой без дистанции, после обновления должен читаться, а не обнуляться
        let suite = "forma.watch.snapshot.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let oldJSON = #"{"steps":1234,"stepGoal":10000,"activeCalories":100,"activeCaloriesGoal":500,"waterMl":750,"waterGoalMl":2500,"updatedAt":0}"#
        defaults.set(Data(oldJSON.utf8), forKey: FormaWatchSnapshot.storageKey)
        let loaded = try XCTUnwrap(FormaWatchSnapshot.load(from: defaults))
        XCTAssertEqual(loaded.steps, 1_234)
        XCTAssertNil(loaded.distanceKm)
    }

    func testOnlyNoticeableChangesAreWorthSending() {
        let base = snapshot(steps: 5_000, calories: 250, water: 1_000)
        XCTAssertFalse(snapshot(steps: 5_040, calories: 254, water: 1_000).differsEnoughToSend(from: base))
        XCTAssertTrue(snapshot(steps: 5_100, calories: 250, water: 1_000).differsEnoughToSend(from: base))
        XCTAssertTrue(snapshot(steps: 5_000, calories: 260, water: 1_000).differsEnoughToSend(from: base))
        XCTAssertTrue(snapshot(steps: 5_000, calories: 250, water: 1_250).differsEnoughToSend(from: base))
        XCTAssertTrue(snapshot(stepGoal: 12_000).differsEnoughToSend(from: snapshot(stepGoal: 10_000)))
        XCTAssertTrue(snapshot(distance: 3.2).differsEnoughToSend(from: snapshot(distance: 3.0)))
        XCTAssertFalse(snapshot(distance: 3.05).differsEnoughToSend(from: snapshot(distance: 3.0)))
    }

    // MARK: Общий контейнер

    func testSnapshotSavedToTheSharedContainerCanBeReadBack() throws {
        let suite = "forma.watch.snapshot.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertNil(FormaWatchSnapshot.load(from: defaults))
        let original = snapshot(steps: 1_234, updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        original.save(to: defaults)
        XCTAssertEqual(FormaWatchSnapshot.load(from: defaults), original)
    }
}
