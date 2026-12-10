import Foundation

// MARK: - Данные для компликаций на циферблате часов
//
// Путь данных: телефон (`FormaWatchComplicationSync`) → WatchConnectivity, команда `sync_complication` →
// приложение часов кладёт снимок в общий контейнер App Group → виджет часов читает его оттуда.
// Файл входит в три цели: приложение на телефоне, приложение на часах и расширение виджетов часов,
// поэтому здесь только Foundation и никаких типов телефона.

struct FormaWatchSnapshot: Codable, Equatable {
    var steps: Int
    var stepGoal: Int
    var activeCalories: Double
    var activeCaloriesGoal: Double
    var waterMl: Double
    var waterGoalMl: Double
    var updatedAt: Date
    /// Пройдено за день, км. Необязательное и последнее: старые снимки и сообщения без него читаются,
    /// а поэлементный инициализатор принимает его со значением по умолчанию nil
    var distanceKm: Double?

    static let appGroupId = "group.com.samvel.forma"
    static let storageKey = "forma_watch_complication_snapshot"
    /// Значение ключа `command` в сообщении WatchConnectivity
    static let command = "sync_complication"

    /// Данных ещё нет: цели по умолчанию, значения нулевые
    static let empty = FormaWatchSnapshot(
        steps: 0, stepGoal: 10_000,
        activeCalories: 0, activeCaloriesGoal: 500,
        waterMl: 0, waterGoalMl: 2_500,
        updatedAt: .distantPast
    )

    /// Правдоподобные цифры для галереи виджетов и превью
    static let sample = FormaWatchSnapshot(
        steps: 6_840, stepGoal: 10_000,
        activeCalories: 385, activeCaloriesGoal: 500,
        waterMl: 1_750, waterGoalMl: 2_500,
        updatedAt: Date(),
        distanceKm: 5.1
    )

    // MARK: Доли цели

    var stepsProgress: Double { Self.fraction(Double(steps), of: Double(stepGoal)) }
    var caloriesProgress: Double { Self.fraction(activeCalories, of: activeCaloriesGoal) }
    var waterProgress: Double { Self.fraction(waterMl, of: waterGoalMl) }

    /// Доля от 0 до 1; цель ноль или меньше даёт 0, а не деление на ноль
    static func fraction(_ value: Double, of goal: Double) -> Double {
        guard goal > 0, value.isFinite else { return 0 }
        return min(1, max(0, value / goal))
    }

    // MARK: Сутки

    /// Вчерашние суточные счётчики на циферблате не показываем: цели остаются, значения обнуляются
    func forToday(now: Date = Date(), calendar: Calendar = .current) -> FormaWatchSnapshot {
        guard !calendar.isDate(updatedAt, inSameDayAs: now) else { return self }
        var copy = self
        copy.steps = 0
        copy.activeCalories = 0
        copy.waterMl = 0
        if copy.distanceKm != nil { copy.distanceKm = 0 }
        return copy
    }

    // MARK: Нужно ли отправлять

    /// Новый снимок стоит передать часам, только если он заметно отличается от уже отправленного:
    /// передач в сутки ограниченное число, а мелкие колебания на циферблате не видны.
    func differsEnoughToSend(from old: FormaWatchSnapshot) -> Bool {
        abs(steps - old.steps) >= 100
            || abs(activeCalories - old.activeCalories) >= 10
            || abs(waterMl - old.waterMl) >= 1
            || abs((distanceKm ?? 0) - (old.distanceKm ?? 0)) >= 0.1
            || stepGoal != old.stepGoal
            || activeCaloriesGoal != old.activeCaloriesGoal
            || waterGoalMl != old.waterGoalMl
    }

    // MARK: WatchConnectivity

    /// Словарь из простых типов: WatchConnectivity передаёт только их
    var payload: [String: Any] {
        var message: [String: Any] = [
            "command": Self.command,
            "steps": steps,
            "stepGoal": stepGoal,
            "activeCalories": activeCalories,
            "activeCaloriesGoal": activeCaloriesGoal,
            "waterMl": waterMl,
            "waterGoalMl": waterGoalMl,
            "updatedAt": updatedAt.timeIntervalSince1970
        ]
        // Optional в словарь класть нельзя: ключ есть, только когда дистанция известна
        if let distanceKm { message["distanceKm"] = distanceKm }
        return message
    }

    // MARK: Общий контейнер

    static func load(from defaults: UserDefaults? = UserDefaults(suiteName: appGroupId)) -> FormaWatchSnapshot? {
        guard let data = defaults?.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(FormaWatchSnapshot.self, from: data)
    }

    func save(to defaults: UserDefaults? = UserDefaults(suiteName: FormaWatchSnapshot.appGroupId)) {
        guard let defaults, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

// Инициализатор лежит в расширении: объявленный в самой структуре он убрал бы автоматический поэлементный
// инициализатор, которым пользуются остальные (static let empty, sample, телефон, тесты).
extension FormaWatchSnapshot {
    /// Читает сообщение телефона; любое неполное или чужое сообщение даёт nil
    init?(payload: [String: Any]) {
        guard payload["command"] as? String == Self.command else { return nil }
        func number(_ key: String) -> Double? {
            (payload[key] as? NSNumber)?.doubleValue
        }
        guard
            let steps = number("steps"),
            let stepGoal = number("stepGoal"),
            let activeCalories = number("activeCalories"),
            let activeCaloriesGoal = number("activeCaloriesGoal"),
            let waterMl = number("waterMl"),
            let waterGoalMl = number("waterGoalMl"),
            let updated = number("updatedAt")
        else { return nil }
        self.init(
            steps: Int(steps), stepGoal: Int(stepGoal),
            activeCalories: activeCalories, activeCaloriesGoal: activeCaloriesGoal,
            waterMl: waterMl, waterGoalMl: waterGoalMl,
            updatedAt: Date(timeIntervalSince1970: updated),
            // Необязательная: сообщение телефона старой версии приходит без неё
            distanceKm: number("distanceKm")
        )
    }
}
