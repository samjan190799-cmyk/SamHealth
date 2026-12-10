import Foundation
import SwiftUI
import Combine
import HealthKit
import UserNotifications
#if canImport(WidgetKit)
import WidgetKit
#endif

// MARK: - Менеджер интеграции с Apple Health (HealthKit) и локальным кэшем
@MainActor
public class HealthKitManager: ObservableObject {
    public static let shared = HealthKitManager()
    
    public let healthStore = HKHealthStore()
    
    // MARK: - Флаги состояния
    @Published public var isHealthDataAvailable: Bool = HKHealthStore.isHealthDataAvailable()
    @Published public var isAuthorized: Bool = false
    @Published public var isRequested: Bool = false
    @Published public var authorizationError: String? = nil
    @Published public var showAuthorizationAlert: Bool = false
    @Published public var authorizationAlertMessage: String = ""
    @Published public var isSyncing: Bool = false
    @Published public var lastSyncTime: Date? = nil
    
    // Индикаторы глубокого импорта
    @Published public var isHistoricalSyncInProgress: Bool = false
    @Published public var historicalSyncStatusMessage: String? = nil
    @Published public var historicalSyncStats: (days: Int, workouts: Int, weights: Int) = (0, 0, 0)
    
    // MARK: - Пульс
    @Published public var isLiveHeartRateActive: Bool = false
    @Published public var liveHeartRate: Double = 0.0
    @Published public var latestHeartRate: Double = 0.0
    @Published public var restingHeartRate: Double = 0.0
    public var heartRate: Double {
        isLiveHeartRateActive ? liveHeartRate : latestHeartRate
    }
    
    public var heartRateZone: HeartRateZone {
        HeartRateZone.zone(for: Int(heartRate))
    }
    
    @Published public var isHeartRateMonitoringEnabled: Bool = false
    @Published public var heartRateAlertsEnabled: Bool = false
    @Published public var highHeartRateThreshold: Int = 110
    @Published public var recoveryAlertsEnabled: Bool = false
    
    // MARK: - Основные дневные показатели
    @Published public var stepsToday: Int = 0
    public var todaySteps: Int { stepsToday }
    
    @Published public var todayFloors: Int = 0
    @Published public var stepDistanceKm: Double = 0.0
    public var distanceTodayKm: Double { stepDistanceKm }
    public var distanceMetersToday: Double { stepDistanceKm * 1000.0 }
    
    /// Дистанция за сегодня одним числом для всех экранов. Раньше главная показывала измеренное
    /// значение HealthKit (10,71 км), а тренировки брали максимум из трёх источников, где побеждала
    /// грубая оценка «шаги × 0,75 м» (11,32 км): за один день на двух экранах стояли разные цифры.
    /// Порядок: измерение HealthKit, затем шагомер, и только без измерений — оценка по длине шага.
    public func bestDistanceMetersToday(steps: Int, pedometerMeters: Double) -> Double {
        if distanceMetersToday > 0 { return distanceMetersToday }
        if pedometerMeters > 0 { return pedometerMeters }
        return Double(max(steps, 0)) * 0.75
    }
    
    @Published public var activeEnergyBurned: Double = 0.0
    @Published public var activeEnergyGoal: Double = 500.0
    // MARK: - Расход энергии: единый источник (EnergyModel)
    //
    // Раньше базовый обмен брался из Apple Health, а без данных — заглушка 1 650 ккал; в других местах
    // считался заново по формуле, и на двух экранах стояли разные «дефициты» (−2 344 и −2 060).
    // Теперь на все экраны, ИИ-советы и виджеты работает одна формула Миффлина — Сан-Жеора.
    
    /// Сырое значение «Энергия покоя» из Apple Health за сегодня. В расчётах расхода не участвует:
    /// у части пользователей Health его не отдаёт, и экраны расходились. Показывается только
    /// в центре синхронизации.
    @Published public var basalEnergyBurned: Double = 0.0
    
    /// Профиль для формулы: вес из Health или настроек, рост, возраст и пол из настроек.
    public var energyProfile: EnergyProfile {
        let defaults = UserDefaults.standard
        let storedWeight = defaults.double(forKey: "user_weight")
        let weight = currentWeight > 30 ? currentWeight : (storedWeight > 30 ? storedWeight : EnergyProfile.typicalWeightKg)
        let height = defaults.integer(forKey: "user_height")
        let age = defaults.integer(forKey: "user_age")
        let gender = defaults.string(forKey: "user_gender") ?? "Мужской"
        return EnergyProfile(
            weightKg: weight,
            heightCm: height > 0 ? Double(height) : EnergyProfile.typicalHeightCm,
            ageYears: age > 0 ? Double(age) : EnergyProfile.typicalAgeYears,
            sex: BiologicalSex(storedValue: gender)
        )
    }
    
    /// Базовый обмен за сутки, ккал.
    public var restingEnergyPerDay: Double { EnergyModel.restingEnergyPerDay(energyProfile) }
    
    /// Базовый обмен с начала суток до этого момента.
    public var restingEnergySoFar: Double { EnergyModel.restingEnergySoFar(energyProfile, at: Date()) }
    
    /// «Базовый обмен» для ИИ-советов: суточное значение.
    public var calculatedBasalEnergy: Double { restingEnergyPerDay }
    
    /// Активные калории за сегодня: Apple Health, а без данных — оценка по шагам.
    public var activeEnergyToday: Double { activeEnergyBurned > 0 ? activeEnergyBurned : calculatedStepCalories }
    
    /// Сожжено с начала суток до этого момента: покой пропорционально времени плюс активные калории.
    public var totalEnergyBurned: Double { restingEnergySoFar + activeEnergyToday }
    
    /// Прогноз расхода за весь день: базовый обмен за сутки плюс активные калории, набранные к этому моменту.
    /// От него считаются бюджет калорий на день и целевой дефицит.
    public var projectedDailyEnergy: Double { restingEnergyPerDay + activeEnergyToday }
    
    /// Норма калорий: сохранённая из калибровки или ориентир по профилю.
    public var dailyCalorieGoal: Int {
        EnergyModel.resolveDailyGoal(
            stored: UserDefaults.standard.integer(forKey: EnergyModel.dailyGoalDefaultsKey),
            profile: energyProfile
        )
    }
    
    /// Цели по БЖУ, граммы.
    public var dailyMacroGoals: (protein: Int, fat: Int, carbs: Int) {
        EnergyModel.macroGoals(forCalorieGoal: dailyCalorieGoal)
    }
    
    /// Сальдо на сейчас: съедено минус сожжено к этому моменту. Отрицательное — дефицит.
    public var calorieBalance: Double {
        EnergyModel.balance(consumed: caloriesConsumedToday, burned: totalEnergyBurned)
    }
    
    /// Теоретическое изменение массы тела/жира в граммах за сегодня (7700 ккал = 1 кг жира)
    public var estimatedFatChangeGrams: Double {
        EnergyModel.fatChangeGrams(forBalance: calorieBalance)
    }
    
    /// Текстовая сводка всех съеденных за сегодня блюд для AI-тренеров и нутрициолога
    public var mealsSummaryString: String {
        var baseStr = ""
        if loggedMealsToday.isEmpty {
            if caloriesConsumedToday > 0 {
                baseStr = "Всего съедено за сегодня: \(Int(caloriesConsumedToday)) ккал (Б: \(Int(proteinConsumedToday))г, Ж: \(Int(fatConsumedToday))г, У: \(Int(carbsConsumedToday))г)"
            } else {
                baseStr = "Приемов пищи за сегодня пока не зафиксировано."
            }
        } else {
            baseStr = loggedMealsToday.map { meal in
                let timeStr = AppDateHelper.timeFormatter.string(from: meal.date)
                return "\(meal.category.title) (\(timeStr)): \(meal.name) [\(meal.resolvedTexture.shortBadge)] — \(Int(meal.calories)) ккал (Б: \(Int(meal.protein))г, Ж: \(Int(meal.fat))г, У: \(Int(meal.carbs))г)"
            }.joined(separator: "\n")
        }
        return "\(baseStr)\n• Баланс ЖКТ и консистенции рациона: \(digestiveBalanceSummary)"
    }
    
    public var todayTimingSummary: String {
        let nowStr = AppDateHelper.timeFormatter.string(from: Date())
        var logs: [String] = []
        if waterConsumedToday > 0 {
            logs.append("• Выпито воды: \(Int(waterConsumedToday)) мл (активность зафиксирована к \(nowStr))")
        }
        if !loggedMealsToday.isEmpty {
            logs.append("• Питание (\(loggedMealsToday.count) приемов пищи, \(Int(caloriesConsumedToday)) ккал):")
            for m in loggedMealsToday {
                logs.append("  - \(m.category.title): \(m.name) (\(Int(m.calories)) ккал, Б:\(Int(m.protein))г, Ж:\(Int(m.fat))г, У:\(Int(m.carbs))г)")
            }
        } else if caloriesConsumedToday > 0 {
            logs.append("• Питание: \(Int(caloriesConsumedToday)) ккал (Б: \(Int(proteinConsumedToday))г, Ж: \(Int(fatConsumedToday))г, У: \(Int(carbsConsumedToday))г)")
        }
        if !workoutHistory.isEmpty {
            let todayWorkouts = workoutHistory.filter { Calendar.current.isDateInToday($0.date) }
            for w in todayWorkouts {
                logs.append("• Тренировка: \(w.type), \(w.durationMinutes) мин, \(Int(w.caloriesBurned)) ккал в \(AppDateHelper.timeFormatter.string(from: w.date))")
            }
        }
        return logs.isEmpty ? "Данных о времени приемов пищи/воды пока нет" : logs.joined(separator: "\n")
    }
    
    @Published public var appleExerciseTimeMinutes: Int = 0
    public var exerciseTime: Double { Double(appleExerciseTimeMinutes) }
    @Published public var exerciseGoal: Double = 30.0
    @Published public var appleStandHours: Int = 8
    @Published public var standHoursGoal: Int = 12
    
    // MARK: - Нормативы физической активности ВОЗ (WHO Physical Activity Guidelines 2020)
    public let whoWeeklyModerateTargetMinutes: Int = 150
    public let whoWeeklyOptimalTargetMinutes: Int = 300
    
    /// Суммарные минуты активности за последние 7 дней (тренировки + HealthKit)
    public var weeklyExerciseMinutes: Int {
        let calendar = Calendar.current
        let now = Date()
        guard let weekAgo = calendar.date(byAdding: .day, value: -7, to: now) else {
            return appleExerciseTimeMinutes
        }
        let pastMinutes = workoutHistory
            .filter { $0.date >= weekAgo && !calendar.isDateInToday($0.date) }
            .reduce(0) { $0 + $1.durationMinutes }
        return pastMinutes + appleExerciseTimeMinutes
    }
    
    /// Количество дней с силовыми нагрузками за неделю (ВОЗ рекомендует ≥ 2 дней)
    public var weeklyStrengthDaysCount: Int {
        let calendar = Calendar.current
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let strengthWorkouts = workoutHistory.filter { workout in
            guard workout.date >= weekAgo else { return false }
            let t = workout.type.lowercased()
            return t.contains("сил") || t.contains("strength") || t.contains("gym") || t.contains("кроссфит") || t.contains("crossfit") || t.contains("гантел") || t.contains("штанга")
        }
        let uniqueDays = Set(strengthWorkouts.map { calendar.startOfDay(for: $0.date) })
        return uniqueDays.count
    }
    
    /// Процент выполнения минимальной нормы активности ВОЗ (150 мин)
    public var whoWeeklyProgress: Double {
        Double(weeklyExerciseMinutes) / Double(max(1, whoWeeklyModerateTargetMinutes))
    }
    
    /// Текстовый статус выполнения рекомендаций ВОЗ по активности
    public var whoActivityStatusText: String {
        if weeklyExerciseMinutes >= whoWeeklyOptimalTargetMinutes {
            return "Оптимальная норма ВОЗ достигнута (\(weeklyExerciseMinutes)/300 мин)"
        } else if weeklyExerciseMinutes >= whoWeeklyModerateTargetMinutes {
            return "Базовая норма ВОЗ выполнена (\(weeklyExerciseMinutes)/150 мин)"
        } else {
            let left = whoWeeklyModerateTargetMinutes - weeklyExerciseMinutes
            return "Еще \(left) мин до нормы ВОЗ (\(weeklyExerciseMinutes)/150 мин)"
        }
    }
    
    @Published public var currentWeight: Double = 74.5
    @Published public var weightTrend: WeightTrendType = .stable
    
    // MARK: - Сон и Фазы
    @Published public var todaySleepHours: Double = 0.0
    public var sleepDuration: Double { todaySleepHours }
    @Published public var deepSleepDuration: Double = 0.0
    @Published public var remSleepDuration: Double = 0.0
    @Published public var coreSleepDuration: Double = 0.0
    @Published public var awakeDuration: Double = 0.0
    @Published public var sleepQualityScore: Int = 0
    
    // MARK: - Кардио и Восстановление (HRV, VO2 Max, SpO2)
    @Published public var hrvSDNN: Double = 0.0 // мс (Вариабельность пульса)
    @Published public var recoveryScore: Int = 0 // 0-100%
    @Published public var stressLevel: String = "--"
    @Published public var vo2Max: Double = 0.0 // мл/кг/мин (Кардиовыносливость)
    @Published public var cardioFitnessLevel: String = "--"
    @Published public var walkingHeartRateAverage: Double = 0.0 // уд/мин
    @Published public var bloodOxygen: Double = 0.0 // %
    @Published public var respiratoryRate: Double = 0.0 // вдохов/мин
    
    // MARK: - Вода и Напитки
    @Published public var waterConsumedToday: Double = 0.0
    public var waterConsumed: Double {
        get { waterConsumedToday }
        set { waterConsumedToday = newValue; saveLocalData() }
    }
    @Published public var waterGoal: Double = 2500.0
    @Published public var isAdaptiveWaterGoalEnabled: Bool = true
    @Published public var loggedBeveragesToday: [LoggedBeverageRecord] = []
    @Published public var sessionSpilledWaterMl: Double = 0.0
    
    public var totalFluidVolumeToday: Double {
        if loggedBeveragesToday.isEmpty {
            return waterConsumedToday
        }
        return loggedBeveragesToday.reduce(0.0) { $0 + $1.volumeMl }
    }
    
    public var beverageCaloriesToday: Double {
        loggedBeveragesToday.reduce(0.0) { $0 + $1.calories }
    }
    
    public var beveragesSummaryString: String {
        if loggedBeveragesToday.isEmpty {
            return waterConsumedToday > 0 ? "Чистая вода: \(Int(waterConsumedToday)) мл" : "Записей о воде пока нет"
        }
        let list = loggedBeveragesToday.map {
            "\($0.beverageType.emoji) \($0.displayName) (\(Int($0.volumeMl)) мл)"
        }.joined(separator: ", ")
        return "\(list) • Всего жидкости: \(Int(totalFluidVolumeToday)) мл (эффективная гидратация: \(Int(waterConsumedToday)) мл, калории: \(Int(beverageCaloriesToday)) ккал)"
    }
    
    // MARK: - Умная физиологическая адаптивная норма гидратации (Smart Dynamic Hydration)
    
    /// Базовая потребность в воде (если пользователь явно выбрал норму, берем её за основу, иначе 35 мл/кг)
    public var baseWaterNorm: Double {
        if waterGoal > 0 {
            return waterGoal
        }
        return currentWeight > 0 ? max(2000.0, currentWeight * 35.0) : 2500.0
    }
    
    /// Добавка на восполнение потерь влаги с потом от активных тренировок (0.75 мл на 1 сожженную активную ккал)
    public var activityHydrationBonus: Double {
        let burn = activeEnergyBurned > 0 ? activeEnergyBurned : calculatedStepCalories
        return min(1500.0, (burn * 0.75 / 25.0).rounded() * 25.0)
    }
    
    /// Добавка за повышенную шаговую активность сверх базовой нормы (начиная с 6 000 шагов: +100 мл за каждые 2 000 шагов)
    public var stepHydrationBonus: Double {
        let extraSteps = max(0, stepsToday - 6000)
        let bonus = (Double(extraSteps) / 2000.0) * 100.0
        return min(600.0, (bonus / 25.0).rounded() * 25.0)
    }
    
    /// Объем воды, необходимый для компенсации диуретического эффекта кофеина, энергетиков и алкоголя
    public var caffeineAndAlcoholDehydrationCompensation: Double {
        var comp = 0.0
        for bev in loggedBeveragesToday {
            switch bev.beverageType {
            case .coffee, .energyDrink:
                comp += bev.volumeMl * 0.5 // выпил 200 мл кофе -> нужно +100 мл воды для компенсации
            case .alcohol:
                comp += bev.volumeMl * 0.8 // алкоголь сильно обезвоживает
            case .soda:
                comp += bev.volumeMl * 0.2 // сахар замедляет гидратацию
            default:
                break
            }
        }
        return (comp / 25.0).rounded() * 25.0
    }
    
    /// Поступление чистой жидкости с первыми блюдами (супы, бульоны на 80% состоят из воды)
    public var soupHydrationVolume: Double {
        let soups = loggedMealsToday.filter { $0.resolvedTexture == .liquidSoup }
        let totalSoupWeight = soups.reduce(0.0) { $0 + $1.weightGrams }
        return (totalSoupWeight * 0.80 / 25.0).rounded() * 25.0
    }
    
    /// Итоговая адаптивная динамическая норма воды на сегодня
    public var dynamicWaterGoal: Double {
        guard isAdaptiveWaterGoalEnabled else {
            return waterGoal > 0 ? waterGoal : 2500.0
        }
        let total = baseWaterNorm + activityHydrationBonus + stepHydrationBonus + caffeineAndAlcoholDehydrationCompensation
        return (total / 50.0).rounded() * 50.0
    }
    
    /// Актуальная целевая норма воды для отображения и виджетов
    public var effectiveWaterGoal: Double {
        if !isAdaptiveWaterGoalEnabled && waterGoal > 0 {
            return waterGoal
        }
        return dynamicWaterGoal > 0 ? dynamicWaterGoal : (waterGoal > 0 ? waterGoal : 2500.0)
    }
    
    /// Установка персональной цели воды с гарантированной синхронизацией
    public func setWaterGoal(_ goal: Double, isAdaptive: Bool? = nil) {
        self.waterGoal = goal
        if let isAdaptive = isAdaptive {
            self.isAdaptiveWaterGoalEnabled = isAdaptive
            UserDefaults.standard.set(isAdaptive, forKey: "is_adaptive_water_goal_enabled")
            UserDefaults(suiteName: FormaWidgetDataManager.appGroupId)?.set(isAdaptive, forKey: "is_adaptive_water_goal_enabled")
        }
        UserDefaults.standard.set(goal, forKey: "health_water_goal")
        UserDefaults.standard.set(goal, forKey: "local_water_goal")
        UserDefaults(suiteName: FormaWidgetDataManager.appGroupId)?.set(goal, forKey: "health_water_goal")
        UserDefaults(suiteName: FormaWidgetDataManager.appGroupId)?.set(goal, forKey: "w_water_goal")
        saveLocalData()
        syncWidgetsData(force: true)
    }
    
    /// Суммарная эффективная гидратация с учетом напитков и супов
    public var totalHydrationWithSoups: Double {
        waterConsumedToday + soupHydrationVolume
    }
    
    /// Количество выпитых порций кофе / энергетиков за сегодня
    public var caffeineDrinkCountToday: Int {
        loggedBeveragesToday.filter { $0.beverageType == .coffee || $0.beverageType == .energyDrink }.count
    }
    
    /// Требуется ли компенсаторный стакан воды прямо сейчас
    public var needsCaffeineWaterCompensation: Bool {
        guard let lastDiuretic = loggedBeveragesToday.last(where: {
            $0.beverageType == .coffee || $0.beverageType == .energyDrink || $0.beverageType == .alcohol
        }) else {
            return false
        }
        let waterAfter = loggedBeveragesToday
            .filter { $0.beverageType == .water || $0.beverageType == .sparklingWater }
            .filter { $0.date >= lastDiuretic.date }
            .reduce(0.0) { $0 + $1.volumeMl }
        return waterAfter < 180.0
    }
    
    // MARK: - Трекер кофеина и Окно сна (Caffeine Safety & Sleep Window)
    
    /// Суммарное количество потребленного кофеина за сегодня (мг)
    public var caffeineConsumedTodayMg: Double {
        loggedBeveragesToday.reduce(0.0) { $0 + $1.caffeineMg }
    }
    
    /// Безопасный суточный лимит кофеина для взрослого человека (FDA / EFSA: 400 мг)
    public let caffeineSafeDailyLimitMg: Double = 400.0
    
    /// Оставшийся безопасный бюджет кофеина на сегодня (мг)
    public var caffeineRemainingBudgetMg: Double {
        max(0.0, caffeineSafeDailyLimitMg - caffeineConsumedTodayMg)
    }
    
    /// Время последнего приема напитка с кофеином
    public var lastCaffeineIntakeDate: Date? {
        loggedBeveragesToday.filter { $0.caffeineMg > 0 }.max(by: { $0.date < $1.date })?.date
    }
    
    /// Оценка текущего активного уровня кофеина в крови (мг) по модели экспоненциального полувыведения (5.5 ч)
    public var caffeineActiveInBloodMg: Double {
        let now = Date()
        var activeTotal = 0.0
        for bev in loggedBeveragesToday where bev.caffeineMg > 0 {
            let elapsedHours = max(0, now.timeIntervalSince(bev.date) / 3600.0)
            // Экспоненциальный распад с полупериодом 5.5 ч
            let remaining = bev.caffeineMg * pow(0.5, elapsedHours / 5.5)
            activeTotal += remaining
        }
        return (activeTotal * 10).rounded() / 10
    }
    
    /// Расчет времени, когда уровень кофеина опустится ниже порога глубокого сна (<25 мг)
    public var caffeineSleepCutoffDate: Date? {
        let active = caffeineActiveInBloodMg
        guard active > 25.0 else { return nil }
        let ratio = active / 25.0
        let hoursRemaining = 5.5 * (log(ratio) / log(2.0))
        return Date().addingTimeInterval(hoursRemaining * 3600.0)
    }
    
    /// Статус влияния текущей концентрации кофеина на качество сна
    public var caffeineSleepImpactStatus: CaffeineSleepImpactStatus {
        let active = caffeineActiveInBloodMg
        if active < 25.0 {
            return .safe
        } else if active <= 60.0 {
            return .moderate
        } else {
            return .caution
        }
    }
    
    // MARK: - Питание
    @Published public var caloriesConsumedToday: Double = 0.0
    @Published public var proteinConsumedToday: Double = 0.0
    @Published public var fatConsumedToday: Double = 0.0
    @Published public var carbsConsumedToday: Double = 0.0
    @Published public var fiberConsumedToday: Double = 0.0
    @Published public var sugarConsumedToday: Double = 0.0
    @Published public var sodiumConsumedToday: Double = 0.0 // мг
    
    // MARK: - Стандарты питания ВОЗ (WHO Healthy Diet Fact Sheet #394)
    
    /// Доля калорий из свободных сахаров (норма ВОЗ: строго < 10%, оптимально < 5%)
    public var freeSugarCaloriePercentage: Double {
        guard caloriesConsumedToday > 0 else { return 0.0 }
        let sugarCalories = sugarConsumedToday * 4.0
        return (sugarCalories / caloriesConsumedToday) * 100.0
    }
    
    /// Статус соответствия сахара критериям ВОЗ
    public var whoSugarStatus: (isSafe: Bool, text: String) {
        if sugarConsumedToday == 0 {
            return (true, "Норма ВОЗ соблюдена (<10%)")
        }
        let pct = freeSugarCaloriePercentage
        if pct <= 5.0 {
            return (true, "Идеальный уровень ВОЗ (<5% ккал)")
        } else if pct <= 10.0 {
            return (true, "Норма ВОЗ соблюдена (<10% ккал)")
        } else {
            return (false, "Превышение нормы ВОЗ (>10% ккал)")
        }
    }
    
    /// Статус соли и натрия по ВОЗ (лимит ВОЗ: 2000 мг натрия = 5 г соли в сутки)
    public var whoSodiumStatus: (isSafe: Bool, text: String) {
        if sodiumConsumedToday <= 2000.0 {
            return (true, "В пределах нормы ВОЗ (<2 г натрия)")
        } else {
            return (false, "Превышение нормы ВОЗ (>2 г натрия)")
        }
    }
    
    /// Прогресс по суточной норме клетчатки (цель ВОЗ: не менее 25 г)
    public var whoFiberStatus: (isGood: Bool, text: String, progress: Double) {
        let target = 25.0
        let progress = min(1.0, fiberConsumedToday / target)
        if fiberConsumedToday >= target {
            return (true, "Норма ВОЗ достигнута (≥25 г)", progress)
        } else {
            let left = target - fiberConsumedToday
            return (false, "Еще \(Int(left)) г до нормы ВОЗ", progress)
        }
    }
    
    @Published public var loggedMealsToday: [LoggedMealRecord] = []
    @Published public var recentMealRecords: [LoggedMealRecord] = []
    
    // MARK: - Баланс ЖКТ и консистенция пищи (Супы / Бульоны vs Плотная еда)
    
    private var _cachedChronologicalMeals: [LoggedMealRecord] = []
    private var _cachedMealsCount: Int = -1
    private var _cachedTodayMealsCount: Int = -1
    
    /// Все недавние приемы пищи в хронологическом порядке (сегодня + недавняя история) с O(1) кэшированием
    public var allMealsChronological: [LoggedMealRecord] {
        if _cachedMealsCount == recentMealRecords.count && _cachedTodayMealsCount == loggedMealsToday.count {
            return _cachedChronologicalMeals
        }
        var map: [UUID: LoggedMealRecord] = [:]
        for m in recentMealRecords { map[m.id] = m }
        for m in loggedMealsToday { map[m.id] = m }
        let sorted = map.values.sorted { $0.date < $1.date }
        _cachedChronologicalMeals = sorted
        _cachedMealsCount = recentMealRecords.count
        _cachedTodayMealsCount = loggedMealsToday.count
        return sorted
    }
    
    /// Количество приемов плотной/твердой пищи подряд с конца хронологии
    public var solidMealStreak: Int {
        let meals = allMealsChronological
        guard !meals.isEmpty else { return 0 }
        var streak = 0
        for m in meals.reversed() {
            if m.resolvedTexture == .solidDense {
                streak += 1
            } else if m.resolvedTexture == .liquidSoup {
                break
            }
        }
        return streak
    }
    
    /// Количество приемов пищи с момента последнего супа/бульона
    public var mealsSinceLastLiquidMealCount: Int {
        let meals = allMealsChronological
        guard !meals.isEmpty else { return 0 }
        var count = 0
        for m in meals.reversed() {
            if m.resolvedTexture == .liquidSoup {
                break
            }
            count += 1
        }
        return count
    }
    
    /// Последний зафиксированный прием жидкого блюда (суп, бульон)
    public var lastLiquidMeal: LoggedMealRecord? {
        allMealsChronological.reversed().first { $0.resolvedTexture == .liquidSoup }
    }
    
    /// Сколько часов прошло с последнего приема супа/бульона
    public var hoursSinceLastLiquidMeal: Double? {
        guard let last = lastLiquidMeal else { return nil }
        return max(0, Date().timeIntervalSince(last.date) / 3600.0)
    }
    
    /// Процент жидких и легких блюд за последние дни
    public var liquidMealRatioRecent: Double {
        let meals = allMealsChronological
        guard !meals.isEmpty else { return 0.5 }
        let liquidCount = meals.filter { $0.resolvedTexture == .liquidSoup }.count
        return Double(liquidCount) / Double(meals.count)
    }
    
    /// Текущий статус баланса рациона (супы vs плотная еда)
    public var digestiveBalanceStatus: DigestiveBalanceStatus {
        let streak = solidMealStreak
        let mealsSinceSoup = mealsSinceLastLiquidMealCount
        let hours = hoursSinceLastLiquidMeal
        
        if lastLiquidMeal == nil && mealsSinceSoup >= 3 {
            return .heavyWarning
        }
        
        if streak >= 4 || (hours ?? 0) >= 36 {
            return .heavyWarning
        } else if streak >= 2 || mealsSinceSoup >= 3 || (hours ?? 0) >= 20 {
            return .needsLiquid
        } else if streak == 1 || (hours ?? 0) < 14 {
            return .moderate
        } else if lastLiquidMeal != nil && (hours ?? 0) < 10 {
            return .optimal
        } else {
            return .moderate
        }
    }
    
    /// Рекомендация по разнообразию рациона
    public var digestiveRecommendationText: String {
        switch digestiveBalanceStatus {
        case .optimal:
            return "Отличный баланс рациона! Присутствие жидких блюд поддерживает комфортное насыщение и правильный водный баланс."
        case .moderate:
            return "Баланс в норме. Старайтесь включать первое блюдо (суп или бульон) хотя бы раз в 1-2 дня."
        case .needsLiquid:
            return "Вы уже несколько приемов пищи подряд едите сухую плотную еду. Для разнообразия и комфорта добавьте на следующий прием теплый суп или бульон."
        case .heavyWarning:
            return "Длительное преобладание сухой пищи в рационе. Рекомендуем добавить теплый согревающий бульон или легкий овощной крем-суп!"
        }
    }
    
    /// Текстовая сводка для ИИ-нутрициолога и тренеров
    public var digestiveBalanceSummary: String {
        let streak = solidMealStreak
        let mealsSince = mealsSinceLastLiquidMealCount
        let lastSoupStr: String
        if let last = lastLiquidMeal {
            let dateStr = AppDateHelper.dayMonth(from: last.date)
            let timeStr = AppDateHelper.timeFormatter.string(from: last.date)
            lastSoupStr = "\(last.name) (\(dateStr) в \(timeStr))"
        } else {
            lastSoupStr = "в недавней истории не зафиксирован"
        }
        
        return "Баланс рациона: \(digestiveBalanceStatus.title). Стрик плотной пищи подряд: \(streak) приемов (всего без супов: \(mealsSince)). Последний суп/бульон: \(lastSoupStr). Рекомендация: \(digestiveRecommendationText)"
    }
    
    // MARK: - Списки и История
    @Published public var weeklySteps: [WeeklyStepsData] = []
    @Published public var workoutHistory: [WorkoutRecord] = []
    @Published public var weightHistory: [WeightRecord] = []
    @Published public var dailyActivityHistory: [String: DailyActivitySummary] = [:]
    @Published public var nutritionHistory: [DailyNutritionRecord] = []
    @Published public var lastWorkoutString: String = "Нет записей"
    
    public var calculatedStepCalories: Double {
        let weight = currentWeight > 30 ? currentWeight : 74.5
        let factor = (weight / 70.0) * 0.042
        let steps = max(stepsToday, BackgroundStepManager.shared.stepsToday)
        return Double(steps) * factor
    }
    
    private var activeTrackingDayKey: String {
        get {
            UserDefaults.standard.string(forKey: "health_active_tracking_day_key") ?? ""
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "health_active_tracking_day_key")
        }
    }
    
    private var todayKey: String {
        AppDateHelper.todayKey
    }
    
    public init() {
        if self.activeTrackingDayKey.isEmpty {
            self.activeTrackingDayKey = self.todayKey
        }
        checkAndHandleDayRollover()
        loadLocalData()
        checkExistingAuthorization()
        setupDayChangeObservers()
    }
    
    // MARK: - Системные наблюдатели смены календарного дня
    private func setupDayChangeObservers() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.significantTimeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.checkAndHandleDayRollover()
                self.onAppAppear()
            }
        }
        
        NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.checkAndHandleDayRollover()
                self.onAppAppear()
            }
        }
        
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.checkAndHandleDayRollover()
                self.onAppAppear()
            }
        }
    }
    
    /// Проверка смены суток: если наступил новый день, архивирует вчерашние данные,
    /// очищает суточный дневник питания/воды и гарантированно сбрасывает счетчики в 0.
    @discardableResult
    public func checkAndHandleDayRollover() -> Bool {
        let currentKey = todayKey
        if activeTrackingDayKey != currentKey {
            let previousKey = activeTrackingDayKey
            activeTrackingDayKey = currentKey
            
            // Сохраняем вчерашние блюда в долговременную историю перед очисткой суточного дневника
            for meal in self.loggedMealsToday {
                if !self.recentMealRecords.contains(where: { $0.id == meal.id }) {
                    self.recentMealRecords.append(meal)
                }
            }
            if self.recentMealRecords.count > 50 {
                self.recentMealRecords = Array(self.recentMealRecords.suffix(50))
            }
            
            // Фиксируем вчерашнюю активность и шаги в dailyActivityHistory
            if !previousKey.isEmpty {
                let prevSteps = max(
                    self.stepsToday,
                    UserDefaults.standard.integer(forKey: "health_steps_\(previousKey)"),
                    UserDefaults.standard.integer(forKey: "local_steps_\(previousKey)")
                )
                if prevSteps > 0 {
                    let prevDate = AppDateHelper.isoDayFormatter.date(from: previousKey) ?? Date().addingTimeInterval(-86400)
                    let dist = max(
                        self.stepDistanceKm * 1000.0,
                        UserDefaults.standard.double(forKey: "local_step_distance_\(previousKey)"),
                        Double(prevSteps) * 0.75
                    )
                    let dayWorkouts = self.workoutsForDate(prevDate)
                    let workoutCal = dayWorkouts.reduce(0.0) { $0 + $1.caloriesBurned }
                    let cal = max(self.calculatedStepCalories, Double(prevSteps) * 0.04) + workoutCal
                    
                    let summary = DailyActivitySummary(
                        dateKey: previousKey,
                        date: prevDate,
                        steps: prevSteps,
                        distanceMeters: dist,
                        activeCalories: cal
                    )
                    self.dailyActivityHistory[previousKey] = summary
                    if let encoded = try? JSONEncoder().encode(self.dailyActivityHistory) {
                        UserDefaults.standard.set(encoded, forKey: "health_daily_activity_history")
                    }
                }
            }
            
            // Оставляем только то, что относится строго к сегодняшнему дню
            self.loggedMealsToday = self.loggedMealsToday.filter { Calendar.current.isDateInToday($0.date) }
            self.loggedBeveragesToday = self.loggedBeveragesToday.filter { Calendar.current.isDateInToday($0.date) }
            
            // Сбрасываем суточные счетчики активности
            self.stepsToday = 0
            self.stepDistanceKm = 0
            self.todayFloors = 0
            self.activeEnergyBurned = 0
            
            recalculateTodayNutritionTotals()
            recalculateTodayWaterTotals()
            saveLocalDataImmediately()
            return true
        }
        return false
    }
    
    // MARK: - Проверка авторизации при старте
    private func checkExistingAuthorization() {
        guard HKHealthStore.isHealthDataAvailable() else {
            self.isHealthDataAvailable = false
            return
        }
        
        let wasAuthorized = UserDefaults.standard.bool(forKey: "healthkit_authorized_user")
        if wasAuthorized {
            self.isAuthorized = true
            self.isRequested = true
            fetchAllData()
            setupBackgroundObservers()
        }
    }
    
    public func onAppAppear() {
        checkAndHandleDayRollover()
        loadLocalData()
        flushPendingWidgetWaterLogs()
        if isAuthorized {
            fetchAllData()
        } else if HKHealthStore.isHealthDataAvailable() {
            if !UserDefaults.standard.bool(forKey: "healthkit_auto_prompted_v3") {
                // Новому пользователю Apple Health предлагает экран онбординга, а не системное окно сразу при запуске
                guard FormaOnboarding.isDone else { return }
                UserDefaults.standard.set(true, forKey: "healthkit_auto_prompted_v3")
                requestAuthorization()
            } else {
                checkHealthDataAndAutoEnable()
            }
        }
    }
    
    /// Сброс накопленных записей воды из интерактивных виджетов в HealthKit
    public func flushPendingWidgetWaterLogs() {
        let defaultsList: [UserDefaults] = [
            UserDefaults(suiteName: FormaWidgetDataManager.appGroupId),
            UserDefaults.standard
        ].compactMap { $0 }
        
        var totalPending: Double = 0
        for def in defaultsList {
            let pending = def.double(forKey: "forma_pending_widget_water_ml")
            if pending > 0 {
                totalPending += pending
                def.set(0.0, forKey: "forma_pending_widget_water_ml")
                def.synchronize()
            }
        }
        
        if totalPending > 0 {
            addBeverage(type: .water, volumeMl: totalPending)
        }
    }
    
    public func checkHealthDataAndAutoEnable() {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        guard let stepsType = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return }
        
        let now = Date()
        let startOfDay = Calendar.current.startOfDay(for: now)
        let predicate = HKQuery.predicateForSamples(withStart: startOfDay, end: now, options: .strictStartDate)
        
        let query = HKStatisticsQuery(quantityType: stepsType, quantitySamplePredicate: predicate, options: .cumulativeSum) { [weak self] _, statistics, _ in
            if let sum = statistics?.sumQuantity() {
                let steps = sum.doubleValue(for: .count())
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                        self.isAuthorized = true
                    }
                    UserDefaults.standard.set(true, forKey: "healthkit_authorized_user")
                    if steps > 0 {
                        self.stepsToday = Int(steps)
                    }
                    self.fetchAllData()
                    self.setupBackgroundObservers()
                    Task {
                        await self.syncFullHistoricalData(daysBack: 365)
                    }
                }
            }
        }
        healthStore.execute(query)
    }
    
    // MARK: - Запрос разрешений Apple Health
    public func requestAuthorization() {
        guard HKHealthStore.isHealthDataAvailable() else {
            self.isHealthDataAvailable = false
            return
        }
        
        var readTypes: Set<HKObjectType> = []
        var shareTypes: Set<HKSampleType> = []
        
        // Шаги и движение
        if let steps = HKQuantityType.quantityType(forIdentifier: .stepCount) {
            readTypes.insert(steps)
            shareTypes.insert(steps)
        }
        if let distance = HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning) {
            readTypes.insert(distance)
            shareTypes.insert(distance)
        }
        if let flights = HKQuantityType.quantityType(forIdentifier: .flightsClimbed) {
            readTypes.insert(flights)
        }
        
        // Энергия и кольца
        if let activeEnergy = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned) {
            readTypes.insert(activeEnergy)
            shareTypes.insert(activeEnergy)
        }
        if let basalEnergy = HKQuantityType.quantityType(forIdentifier: .basalEnergyBurned) {
            readTypes.insert(basalEnergy)
        }
        if let exerciseTime = HKQuantityType.quantityType(forIdentifier: .appleExerciseTime) {
            readTypes.insert(exerciseTime)
        }
        if let standHour = HKCategoryType.categoryType(forIdentifier: .appleStandHour) {
            readTypes.insert(standHour)
        }
        
        // Пульс и кардио
        if let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate) {
            readTypes.insert(heartRate)
            shareTypes.insert(heartRate)
        }
        if let restingHR = HKQuantityType.quantityType(forIdentifier: .restingHeartRate) {
            readTypes.insert(restingHR)
        }
        if let walkingHR = HKQuantityType.quantityType(forIdentifier: .walkingHeartRateAverage) {
            readTypes.insert(walkingHR)
        }
        if let hrv = HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN) {
            readTypes.insert(hrv)
        }
        if let vo2 = HKQuantityType.quantityType(forIdentifier: .vo2Max) {
            readTypes.insert(vo2)
        }
        if let spo2 = HKQuantityType.quantityType(forIdentifier: .oxygenSaturation) {
            readTypes.insert(spo2)
        }
        if let resp = HKQuantityType.quantityType(forIdentifier: .respiratoryRate) {
            readTypes.insert(resp)
        }
        
        // Сон
        if let sleep = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) {
            readTypes.insert(sleep)
            shareTypes.insert(sleep)
        }
        
        // Вес
        if let weight = HKQuantityType.quantityType(forIdentifier: .bodyMass) {
            readTypes.insert(weight)
            shareTypes.insert(weight)
        }
        
        // Вода и Питание (Макро и Микронутриенты)
        if let water = HKQuantityType.quantityType(forIdentifier: .dietaryWater) {
            readTypes.insert(water)
            shareTypes.insert(water)
        }
        if let energyConsumed = HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed) {
            readTypes.insert(energyConsumed)
            shareTypes.insert(energyConsumed)
        }
        if let protein = HKQuantityType.quantityType(forIdentifier: .dietaryProtein) {
            readTypes.insert(protein)
            shareTypes.insert(protein)
        }
        if let fat = HKQuantityType.quantityType(forIdentifier: .dietaryFatTotal) {
            readTypes.insert(fat)
            shareTypes.insert(fat)
        }
        if let carbs = HKQuantityType.quantityType(forIdentifier: .dietaryCarbohydrates) {
            readTypes.insert(carbs)
            shareTypes.insert(carbs)
        }
        if let fiber = HKQuantityType.quantityType(forIdentifier: .dietaryFiber) {
            readTypes.insert(fiber)
            shareTypes.insert(fiber)
        }
        if let sugar = HKQuantityType.quantityType(forIdentifier: .dietarySugar) {
            readTypes.insert(sugar)
            shareTypes.insert(sugar)
        }
        if let sodium = HKQuantityType.quantityType(forIdentifier: .dietarySodium) {
            readTypes.insert(sodium)
            shareTypes.insert(sodium)
        }
        
        // Тренировки
        let workoutType = HKWorkoutType.workoutType()
        readTypes.insert(workoutType)
        shareTypes.insert(workoutType)
        
        self.isRequested = true
        self.isSyncing = true
        
        healthStore.requestAuthorization(toShare: shareTypes, read: readTypes) { [weak self] success, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isSyncing = false
                if let error = error {
                    self.authorizationError = error.localizedDescription
                    self.isAuthorized = false
                    self.authorizationAlertMessage = "Apple Health: \(error.localizedDescription)\n\nПожалуйста, проверьте «Настройки» -> «Здоровье» -> «Доступ к данным» -> «Forma»."
                    self.showAuthorizationAlert = true
                } else {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                        self.isAuthorized = true
                    }
                    self.authorizationError = nil
                    UserDefaults.standard.set(true, forKey: "healthkit_authorized_user")
                    self.fetchAllData()
                    self.setupBackgroundObservers()
                    
                    // Автоматическая глубокая синхронизация 365 дней истории!
                    Task {
                        await self.syncFullHistoricalData(daysBack: 365)
                    }
                }
            }
        }
    }
    
    public func resetAndReauthorize() {
        requestAuthorization()
    }
    
    public func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString),
              UIApplication.shared.canOpenURL(url) else { return }
        UIApplication.shared.open(url)
    }
    
    // MARK: - Сбор всех данных
    public func fetchAllData(force: Bool = false) {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        if !force, let lastSync = lastSyncTime, Date().timeIntervalSince(lastSync) < 45.0 {
            return
        }
        guard !isSyncing else { return }
        self.isSyncing = true
        
        Task {
            await fetchTodayMetrics()
            await fetchHeartRate()
            await fetchHRV()
            await fetchVO2Max()
            await fetchRestingAndWalkingHeartRate()
            await fetchBloodOxygen()
            await fetchSleepData()
            await fetchWorkouts()
            await fetchWeightHistory()
            await fetchWeeklySteps()
            
            await MainActor.run {
                self.isSyncing = false
                self.lastSyncTime = Date()
                self.saveLocalData()
            }
        }
    }
    
    public func syncAllWithHaptic() {
        let impact = UIImpactFeedbackGenerator(style: .medium)
        impact.impactOccurred()
        
        fetchAllData(force: true)
        
        Task {
            await syncFullHistoricalData(daysBack: 365)
            await MainActor.run {
                let notif = UINotificationFeedbackGenerator()
                notif.notificationOccurred(.success)
            }
        }
    }
    
    // MARK: - Запросы метрик за сегодня
    private func fetchTodayMetrics() async {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: Date())
        let predicate = HKQuery.predicateForSamples(withStart: startOfDay, end: Date(), options: .strictStartDate)
        
        // 1. Шаги (если 0 в HealthKit — сбрасываем в 0, а не оставляем вчерашние)
        if let stepsType = HKQuantityType.quantityType(forIdentifier: .stepCount) {
            let steps = await executeSumQuantityQuery(type: stepsType, unit: .count(), predicate: predicate)
            self.stepsToday = Int(steps)
        }
        
        // 2. Дистанция
        if let distType = HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning) {
            let distMeters = await executeSumQuantityQuery(type: distType, unit: .meter(), predicate: predicate)
            self.stepDistanceKm = distMeters > 0 ? (distMeters / 1000.0) : 0.0
        }
        
        // 3. Этажи
        if let floorsType = HKQuantityType.quantityType(forIdentifier: .flightsClimbed) {
            let floors = await executeSumQuantityQuery(type: floorsType, unit: .count(), predicate: predicate)
            self.todayFloors = Int(floors)
        }
        
        // 4. Активные калории
        if let energyType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned) {
            let energy = await executeSumQuantityQuery(type: energyType, unit: .kilocalorie(), predicate: predicate)
            if energy > 0 {
                self.activeEnergyBurned = energy
            } else {
                self.activeEnergyBurned = self.calculatedStepCalories
            }
        }
        
        // 5. Базовый обмен
        if let basalType = HKQuantityType.quantityType(forIdentifier: .basalEnergyBurned) {
            let basal = await executeSumQuantityQuery(type: basalType, unit: .kilocalorie(), predicate: predicate)
            if basal > 0 {
                self.basalEnergyBurned = basal
            }
        }
        
        // 6. Время упражнений
        if let exerciseType = HKQuantityType.quantityType(forIdentifier: .appleExerciseTime) {
            let exerciseMin = await executeSumQuantityQuery(type: exerciseType, unit: .minute(), predicate: predicate)
            self.appleExerciseTimeMinutes = Int(exerciseMin)
        }
        
        // 7. Вода (строго за сегодня)
        if let waterType = HKQuantityType.quantityType(forIdentifier: .dietaryWater) {
            let waterMl = await executeSumQuantityQuery(type: waterType, unit: .literUnit(with: .milli), predicate: predicate)
            let todayBeverages = loggedBeveragesToday.filter { Calendar.current.isDateInToday($0.date) }
            let localWater = !todayBeverages.isEmpty ? todayBeverages.reduce(0.0) { $0 + $1.effectiveHydrationMl } : UserDefaults.standard.double(forKey: "water_consumed_\(todayKey)")
            self.waterConsumedToday = max(waterMl, localWater)
        }
        
        // 8. Питание (строго за сегодня)
        let todayMeals = loggedMealsToday.filter { Calendar.current.isDateInToday($0.date) }
        let todayMealsCalories = todayMeals.reduce(0.0) { $0 + $1.calories }
        let todayMealsProtein = todayMeals.reduce(0.0) { $0 + $1.protein }
        let todayMealsFat = todayMeals.reduce(0.0) { $0 + $1.fat }
        let todayMealsCarbs = todayMeals.reduce(0.0) { $0 + $1.carbs }
        
        if let foodCalType = HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed) {
            let cal = await executeSumQuantityQuery(type: foodCalType, unit: .kilocalorie(), predicate: predicate)
            let localCal = !todayMeals.isEmpty ? todayMealsCalories : UserDefaults.standard.double(forKey: "nutrition_calories_\(todayKey)")
            self.caloriesConsumedToday = max(cal, localCal)
        }
        if let proteinType = HKQuantityType.quantityType(forIdentifier: .dietaryProtein) {
            let prot = await executeSumQuantityQuery(type: proteinType, unit: .gram(), predicate: predicate)
            let localProt = !todayMeals.isEmpty ? todayMealsProtein : UserDefaults.standard.double(forKey: "nutrition_protein_\(todayKey)")
            self.proteinConsumedToday = max(prot, localProt)
        }
        if let fatType = HKQuantityType.quantityType(forIdentifier: .dietaryFatTotal) {
            let fat = await executeSumQuantityQuery(type: fatType, unit: .gram(), predicate: predicate)
            let localFat = !todayMeals.isEmpty ? todayMealsFat : UserDefaults.standard.double(forKey: "nutrition_fat_\(todayKey)")
            self.fatConsumedToday = max(fat, localFat)
        }
        if let carbsType = HKQuantityType.quantityType(forIdentifier: .dietaryCarbohydrates) {
            let carbs = await executeSumQuantityQuery(type: carbsType, unit: .gram(), predicate: predicate)
            let localCarbs = !todayMeals.isEmpty ? todayMealsCarbs : UserDefaults.standard.double(forKey: "nutrition_carbs_\(todayKey)")
            self.carbsConsumedToday = max(carbs, localCarbs)
        }
        
        // Обновляем дневную сводку
        let summary = DailyActivitySummary(
            dateKey: todayKey,
            date: Date(),
            steps: stepsToday,
            distanceMeters: stepDistanceKm * 1000.0,
            activeCalories: activeEnergyBurned
        )
        self.dailyActivityHistory[todayKey] = summary
    }
    
    // MARK: - Расчет индекса восстановления
    public func calculateRecoveryScore(hrv: Double, restingHR: Double) -> (score: Int, stress: String) {
        var baseScore = Int((hrv / 65.0) * 80.0)
        if restingHR > 0 {
            if restingHR < 60 {
                baseScore += 10
            } else if restingHR > 75 {
                baseScore -= 10
            }
        }
        let finalScore = max(10, min(100, baseScore))
        let stress: String
        if finalScore >= 75 {
            stress = "Низкий"
        } else if finalScore >= 45 {
            stress = "Умеренный"
        } else {
            stress = "Повышенный"
        }
        return (finalScore, stress)
    }
    
    // MARK: - Пульс и Кардиопоказатели
    private func fetchHeartRate() async {
        guard let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return }
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: hrType, predicate: nil, limit: 1, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                if let sample = samples?.first as? HKQuantitySample {
                    let hr = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                    DispatchQueue.main.async {
                        self?.latestHeartRate = hr
                    }
                }
                continuation.resume()
            }
            self.healthStore.execute(query)
        }
    }
    
    private func fetchHRV() async {
        guard let hrvType = HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN) else { return }
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: hrvType, predicate: nil, limit: 1, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                if let sample = samples?.first as? HKQuantitySample {
                    let hrv = sample.quantity.doubleValue(for: .secondUnit(with: .milli))
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.hrvSDNN = hrv
                        let recovery = self.calculateRecoveryScore(hrv: hrv, restingHR: self.restingHeartRate)
                        self.recoveryScore = recovery.score
                        self.stressLevel = recovery.stress
                    }
                }
                continuation.resume()
            }
            self.healthStore.execute(query)
        }
    }
    
    private func fetchVO2Max() async {
        guard let vo2Type = HKQuantityType.quantityType(forIdentifier: .vo2Max) else { return }
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: vo2Type, predicate: nil, limit: 1, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                if let sample = samples?.first as? HKQuantitySample {
                    let vo2 = sample.quantity.doubleValue(for: HKUnit(from: "ml/kg*min"))
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.vo2Max = vo2
                        if vo2 >= 48.0 {
                            self.cardioFitnessLevel = "Высокая"
                        } else if vo2 >= 38.0 {
                            self.cardioFitnessLevel = "Выше среднего"
                        } else if vo2 >= 30.0 {
                            self.cardioFitnessLevel = "Средняя"
                        } else {
                            self.cardioFitnessLevel = "Ниже среднего"
                        }
                    }
                }
                continuation.resume()
            }
            self.healthStore.execute(query)
        }
    }
    
    private func fetchRestingAndWalkingHeartRate() async {
        if let rhrType = HKQuantityType.quantityType(forIdentifier: .restingHeartRate) {
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            await withCheckedContinuation { continuation in
                let query = HKSampleQuery(sampleType: rhrType, predicate: nil, limit: 1, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                    if let sample = samples?.first as? HKQuantitySample {
                        let rhr = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                        DispatchQueue.main.async {
                            self?.restingHeartRate = rhr
                        }
                    }
                    continuation.resume()
                }
                self.healthStore.execute(query)
            }
        }
        
        if let whrType = HKQuantityType.quantityType(forIdentifier: .walkingHeartRateAverage) {
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            await withCheckedContinuation { continuation in
                let query = HKSampleQuery(sampleType: whrType, predicate: nil, limit: 1, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                    if let sample = samples?.first as? HKQuantitySample {
                        let whr = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                        DispatchQueue.main.async {
                            self?.walkingHeartRateAverage = whr
                        }
                    }
                    continuation.resume()
                }
                self.healthStore.execute(query)
            }
        }
    }
    
    private func fetchBloodOxygen() async {
        if let spo2Type = HKQuantityType.quantityType(forIdentifier: .oxygenSaturation) {
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            await withCheckedContinuation { continuation in
                let query = HKSampleQuery(sampleType: spo2Type, predicate: nil, limit: 1, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                    if let sample = samples?.first as? HKQuantitySample {
                        let spo2 = sample.quantity.doubleValue(for: .percent()) * 100.0
                        DispatchQueue.main.async {
                            self?.bloodOxygen = spo2
                        }
                    }
                    continuation.resume()
                }
                self.healthStore.execute(query)
            }
        }
        
        if let respType = HKQuantityType.quantityType(forIdentifier: .respiratoryRate) {
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            await withCheckedContinuation { continuation in
                let query = HKSampleQuery(sampleType: respType, predicate: nil, limit: 1, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                    if let sample = samples?.first as? HKQuantitySample {
                        let resp = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                        DispatchQueue.main.async {
                            self?.respiratoryRate = resp
                        }
                    }
                    continuation.resume()
                }
                self.healthStore.execute(query)
            }
        }
    }
    
    // MARK: - Сон и Фазы (Apple Watch Sleep Analysis)
    public func fetchSleepData() async {
        guard HKHealthStore.isHealthDataAvailable(),
              let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) else {
            return
        }
        
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        // Ночное окно: анализируем сон за последние 30 часов, завершившийся сегодня или актуальный
        let searchStart = calendar.date(byAdding: .hour, value: -30, to: now) ?? startOfToday
        let predicate = HKQuery.predicateForSamples(withStart: searchStart, end: now, options: .strictEndDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
        
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: sleepType, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                guard let self = self else {
                    continuation.resume()
                    return
                }
                
                guard let sleepSamples = samples as? [HKCategorySample], !sleepSamples.isEmpty else {
                    DispatchQueue.main.async {
                        self.todaySleepHours = 0.0
                        self.deepSleepDuration = 0.0
                        self.remSleepDuration = 0.0
                        self.coreSleepDuration = 0.0
                        self.awakeDuration = 0.0
                        self.sleepQualityScore = 0
                    }
                    continuation.resume()
                    return
                }
                
                // Фильтруем замеры, относящиеся к ночи/утру текущего дня (завершившиеся после 18:00 вчерашнего дня)
                let cutoffDate = calendar.date(byAdding: .hour, value: -18, to: startOfToday) ?? searchStart
                let relevantSamples = sleepSamples.filter { $0.endDate >= cutoffDate }
                
                var deepSeconds: Double = 0
                var remSeconds: Double = 0
                var coreSeconds: Double = 0
                var unspecifiedSeconds: Double = 0
                var awakeSeconds: Double = 0
                
                for sample in relevantSamples {
                    let duration = sample.endDate.timeIntervalSince(sample.startDate)
                    guard duration > 0 else { continue }
                    
                    if #available(iOS 16.0, *) {
                        switch sample.value {
                        case HKCategoryValueSleepAnalysis.asleepDeep.rawValue:
                            deepSeconds += duration
                        case HKCategoryValueSleepAnalysis.asleepREM.rawValue:
                            remSeconds += duration
                        case HKCategoryValueSleepAnalysis.asleepCore.rawValue:
                            coreSeconds += duration
                        case HKCategoryValueSleepAnalysis.awake.rawValue:
                            awakeSeconds += duration
                        case HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue:
                            unspecifiedSeconds += duration
                        default:
                            // inBed и другие промежуточные статусы не суммируем в чистый сон
                            break
                        }
                    } else {
                        if sample.value == HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue {
                            unspecifiedSeconds += duration
                        }
                    }
                }
                
                let stagedTotalSeconds = deepSeconds + remSeconds + coreSeconds
                let hasStageData = stagedTotalSeconds > 0
                let totalAsleepSeconds = hasStageData ? (stagedTotalSeconds + unspecifiedSeconds) : unspecifiedSeconds
                
                DispatchQueue.main.async {
                    if totalAsleepSeconds > 0 {
                        let totalHours = totalAsleepSeconds / 3600.0
                        self.todaySleepHours = totalHours
                        self.deepSleepDuration = deepSeconds / 3600.0
                        self.remSleepDuration = remSeconds / 3600.0
                        self.coreSleepDuration = coreSeconds / 3600.0
                        self.awakeDuration = awakeSeconds / 3600.0
                        
                        // Честный расчет индекса качества сна:
                        // Базовые баллы по продолжительности (до 75 баллов при 7-9 часах)
                        var score = min(75, Int((totalHours / 8.0) * 75.0))
                        if hasStageData {
                            // Бонусы за полноценные фазы Deep и REM (по 10-15 баллов)
                            if self.deepSleepDuration >= 1.0 { score += 13 }
                            else if self.deepSleepDuration >= 0.5 { score += 7 }
                            
                            if self.remSleepDuration >= 1.0 { score += 12 }
                            else if self.remSleepDuration >= 0.5 { score += 6 }
                        } else {
                            if totalHours >= 7.0 && totalHours <= 9.0 {
                                score += 20
                            } else if totalHours >= 6.0 {
                                score += 10
                            }
                        }
                        self.sleepQualityScore = max(0, min(100, score))
                    } else {
                        self.todaySleepHours = 0.0
                        self.deepSleepDuration = 0.0
                        self.remSleepDuration = 0.0
                        self.coreSleepDuration = 0.0
                        self.awakeDuration = 0.0
                        self.sleepQualityScore = 0
                    }
                    self.saveLocalData()
                }
                continuation.resume()
            }
            self.healthStore.execute(query)
        }
    }
    
    // MARK: - Интеллектуальная дедупликация тренировок без потери данных
    public static func deduplicateWorkouts(_ workouts: [WorkoutRecord]) -> [WorkoutRecord] {
        var unique: [WorkoutRecord] = []
        for w in workouts {
            let isDuplicate = unique.contains { existing in
                WorkoutDuplicateRule.isSame(existing.identity, w.identity)
            }
            if !isDuplicate {
                unique.append(w)
            }
        }
        return unique.sorted(by: { $0.date > $1.date })
    }
    
    // MARK: - Тренировки
    private func fetchWorkouts() async {
        let workoutType = HKWorkoutType.workoutType()
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: workoutType, predicate: nil, limit: 150, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                guard let self = self, let workouts = samples as? [HKWorkout] else {
                    continuation.resume()
                    return
                }
                
                var records: [WorkoutRecord] = []
                for w in workouts {
                    let activityName = self.mapHKWorkoutTypeToString(w.workoutActivityType)
                    let customName = (w.metadata?["WorkoutName"] as? String) ?? activityName
                    let durationMin = max(1, Int(w.duration / 60.0))
                    let calories = w.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0.0
                    
                    let record = WorkoutRecord(
                        id: w.uuid,
                        type: customName,
                        date: w.startDate,
                        durationMinutes: durationMin,
                        caloriesBurned: calories
                    )
                    records.append(record)
                }
                
                DispatchQueue.main.async {
                    // Объединяем полученные из HealthKit тренировки с локальными с устранением дублирования
                    let merged = records + self.workoutHistory
                    self.workoutHistory = HealthKitManager.deduplicateWorkouts(merged)
                    
                    if let last = self.workoutHistory.first {
                        let dateStr = AppDateHelper.dayMonth(from: last.date)
                        self.lastWorkoutString = "\(last.durationMinutes) мин — \(last.type)\n(\(dateStr))"
                    }
                    self.saveLocalData()
                }
                continuation.resume()
            }
            self.healthStore.execute(query)
        }
    }
    
    // MARK: - Вес
    private func fetchWeightHistory() async {
        guard let weightType = HKQuantityType.quantityType(forIdentifier: .bodyMass) else { return }
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
        
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: weightType, predicate: nil, limit: 100, sortDescriptors: [sort]) { [weak self] _, samples, _ in
                guard let self = self, let weightSamples = samples as? [HKQuantitySample] else {
                    continuation.resume()
                    return
                }
                
                var records: [WeightRecord] = []
                for s in weightSamples {
                    let kg = s.quantity.doubleValue(for: .gramUnit(with: .kilo))
                    let rec = WeightRecord(id: s.uuid, date: s.startDate, weight: kg)
                    records.append(rec)
                }
                
                DispatchQueue.main.async {
                    if !records.isEmpty {
                        self.weightHistory = records
                        if let last = records.last {
                            self.currentWeight = last.weight
                        }
                        if records.count >= 2 {
                            let prev = records[records.count - 2].weight
                            let diff = (records.last?.weight ?? 0) - prev
                            if diff > 0.1 { self.weightTrend = .up }
                            else if diff < -0.1 { self.weightTrend = .down }
                            else { self.weightTrend = .stable }
                        }
                    }
                }
                continuation.resume()
            }
            self.healthStore.execute(query)
        }
    }
    
    // MARK: - Недельные шаги
    private func fetchWeeklySteps() async {
        guard let stepsType = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return }
        let calendar = Calendar.current
        let now = Date()
        guard let thirtyDaysAgo = calendar.date(byAdding: .day, value: -30, to: now) else { return }
        let start = calendar.startOfDay(for: thirtyDaysAgo)
        let startOfDayToday = calendar.startOfDay(for: now)
        
        var interval = DateComponents()
        interval.day = 1
        
        let query = HKStatisticsCollectionQuery(
            quantityType: stepsType,
            quantitySamplePredicate: nil,
            options: .cumulativeSum,
            anchorDate: startOfDayToday,
            intervalComponents: interval
        )
        
        await withCheckedContinuation { continuation in
            query.initialResultsHandler = { [weak self] _, results, _ in
                guard let self = self, let stats = results else {
                    continuation.resume()
                    return
                }
                
                var dayItems: [WeeklyStepsData] = []
                var historyDict: [String: DailyActivitySummary] = [:]
                
                let sevenDaysAgo = calendar.date(byAdding: .day, value: -6, to: now) ?? start
                let startOfSevenDays = calendar.startOfDay(for: sevenDaysAgo)
                
                stats.enumerateStatistics(from: start, to: now) { statistic, _ in
                    let steps = statistic.sumQuantity()?.doubleValue(for: .count()) ?? 0
                    let key = AppDateHelper.dayKey(for: statistic.startDate)
                    let distKm = (steps * 0.75) / 1000.0
                    let cal = steps * 0.042
                    
                    let summary = DailyActivitySummary(
                        dateKey: key,
                        date: statistic.startDate,
                        steps: Int(steps),
                        distanceMeters: distKm * 1000.0,
                        activeCalories: cal
                    )
                    historyDict[key] = summary
                    
                    if statistic.startDate >= startOfSevenDays {
                        let dayName = AppDateHelper.dayOfWeekShort(from: statistic.startDate)
                        dayItems.append(WeeklyStepsData(day: dayName, steps: Int(steps)))
                    }
                }
                
                Task { @MainActor [weak self] in
                    guard let self = self else {
                        continuation.resume()
                        return
                    }
                    if !dayItems.isEmpty {
                        self.weeklySteps = dayItems
                    }
                    if !historyDict.isEmpty {
                        self.dailyActivityHistory.merge(historyDict) { _, new in new }
                    }
                    self.saveLocalData()
                    continuation.resume()
                }
            }
            self.healthStore.execute(query)
        }
    }
    
    // MARK: - Автоматическая Глубокая Синхронизация Истории (365 дней)
    public func syncFullHistoricalData(daysBack: Int = 365) async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        
        await MainActor.run {
            self.isHistoricalSyncInProgress = true
            self.historicalSyncStatusMessage = "Синхронизация истории здоровья (365 дней)..."
        }
        
        let calendar = Calendar.current
        let now = Date()
        guard let startDate = calendar.date(byAdding: .day, value: -daysBack, to: now) else {
            await MainActor.run { self.isHistoricalSyncInProgress = false }
            return
        }
        let startOfDayToday = calendar.startOfDay(for: now)
        let startQueryDate = calendar.startOfDay(for: startDate)
        
        var interval = DateComponents()
        interval.day = 1
        
        // 1. Шаги за 365 дней
        if let stepsType = HKQuantityType.quantityType(forIdentifier: .stepCount) {
            let stepsQuery = HKStatisticsCollectionQuery(
                quantityType: stepsType,
                quantitySamplePredicate: nil,
                options: .cumulativeSum,
                anchorDate: startOfDayToday,
                intervalComponents: interval
            )
            
            await withCheckedContinuation { continuation in
                stepsQuery.initialResultsHandler = { [weak self] _, results, _ in
                    guard let self = self, let stats = results else {
                        continuation.resume()
                        return
                    }
                    
                    var historyDict: [String: DailyActivitySummary] = [:]
                    
                    stats.enumerateStatistics(from: startQueryDate, to: now) { statistic, _ in
                        let key = AppDateHelper.dayKey(for: statistic.startDate)
                        let steps = statistic.sumQuantity()?.doubleValue(for: .count()) ?? 0
                        let distKm = (steps * 0.75) / 1000.0
                        let cal = steps * 0.042
                        
                        let summary = DailyActivitySummary(
                            dateKey: key,
                            date: statistic.startDate,
                            steps: Int(steps),
                            distanceMeters: distKm * 1000.0,
                            activeCalories: cal
                        )
                        historyDict[key] = summary
                    }
                    
                    Task { @MainActor [weak self] in
                        guard let self = self else {
                            continuation.resume()
                            return
                        }
                        if !historyDict.isEmpty {
                            self.dailyActivityHistory.merge(historyDict) { _, new in new }
                        }
                        self.saveLocalData()
                        continuation.resume()
                    }
                }
                self.healthStore.execute(stepsQuery)
            }
        }
        
        // 2. Тренировки и Вес
        await fetchWorkouts()
        await fetchWeightHistory()
        
        await MainActor.run {
            self.historicalSyncStats = (self.dailyActivityHistory.count, self.workoutHistory.count, self.weightHistory.count)
            self.isHistoricalSyncInProgress = false
            self.historicalSyncStatusMessage = nil
            self.lastSyncTime = Date()
            self.saveLocalData()
        }
    }
    
    // MARK: - Фоновые наблюдатели
    public func setupBackgroundObservers() {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        
        // Наблюдатель за шагами
        if let stepsType = HKQuantityType.quantityType(forIdentifier: .stepCount) {
            let query = HKObserverQuery(sampleType: stepsType, predicate: nil) { [weak self] _, completionHandler, _ in
                Task { @MainActor in
                    await self?.fetchTodayMetrics()
                    // Раньше фоновый путь обновлял только HealthKitManager, а уведомления о целях (50/80/100%)
                    // рассылает менеджер шагов, который в фоне никто не вызывал.
                    if let self {
                        BackgroundStepManager.shared.syncWithHealthKit(steps: self.stepsToday)
                    }
                    completionHandler()
                }
            }
            healthStore.execute(query)
            healthStore.enableBackgroundDelivery(for: stepsType, frequency: .immediate) { _, _ in }
        }
        
        // Наблюдатель за тренировками
        let workoutType = HKWorkoutType.workoutType()
        let wQuery = HKObserverQuery(sampleType: workoutType, predicate: nil) { [weak self] _, completionHandler, _ in
            Task {
                await self?.fetchWorkouts()
                completionHandler()
            }
        }
        healthStore.execute(wQuery)
        healthStore.enableBackgroundDelivery(for: workoutType, frequency: .immediate) { _, _ in }
        
        // Наблюдатель за сном (Apple Watch / Apple Health)
        if let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) {
            let sQuery = HKObserverQuery(sampleType: sleepType, predicate: nil) { [weak self] _, completionHandler, _ in
                Task {
                    await self?.fetchSleepData()
                    completionHandler()
                }
            }
            healthStore.execute(sQuery)
            healthStore.enableBackgroundDelivery(for: sleepType, frequency: .immediate) { _, _ in }
        }
    }
    
    public func setupHeartRateObserver() {
        // Фоновый мониторинг пульса
    }
    
    // MARK: - Запись данных в Apple Health и локально
    
    /// Запись «закончил только что» (например, из чата с тренером). Опыт не даёт: занятие не подтверждено датчиками.
    @discardableResult
    public func saveWorkout(activityType: String, durationMinutes: Int, caloriesBurned: Double) -> Bool {
        let now = Date()
        let start = now.addingTimeInterval(-Double(durationMinutes) * 60.0)
        return saveWorkout(activityType: activityType, startDate: start, endDate: now, activeEnergyBurned: caloriesBurned, distance: 0.0)
    }
    
    /// Записывает тренировку в историю, Apple Health и виджеты.
    /// - Parameter awardsXP: начислить опыт за завершённую тренировку (`WorkoutRewardPolicy.completionXP`).
    ///   Опыт начисляется здесь и только здесь, один раз за тренировку. Импорт истории и ручные записи его не дают.
    /// - Returns: `true`, если тренировка записана; `false`, если она короче минуты или это повтор уже
    ///   записанной (например, то же занятие снова пришло с часов): тогда нет ни калорий, ни записи в Health, ни опыта.
    @discardableResult
    public func saveWorkout(activityType: String, startDate: Date, endDate: Date, activeEnergyBurned: Double, distance: Double, awardsXP: Bool = false) -> Bool {
        // Тренировки короче минуты не пишем: раньше «старт → сразу финиш» сохранял минутную запись и давал XP
        guard WorkoutRecordingPolicy.isRecordable(durationSeconds: Int(endDate.timeIntervalSince(startDate))) else { return false }
        let durationMinutes = max(1, Int(endDate.timeIntervalSince(startDate) / 60.0))
        
        let record = WorkoutRecord(
            type: activityType,
            date: startDate,
            durationMinutes: durationMinutes,
            caloriesBurned: activeEnergyBurned
        )
        
        // Повтор уже записанного занятия: раньше калории прибавлялись второй раз, в Health писалась вторая
        // тренировка, а опыт начислялся снова
        let existingIdentities = self.workoutHistory.map { $0.identity }
        guard !WorkoutDuplicateRule.isDuplicate(record.identity, of: existingIdentities) else { return false }
        
        self.workoutHistory = HealthKitManager.deduplicateWorkouts([record] + self.workoutHistory)
        
        if Calendar.current.isDateInToday(startDate) {
            let currentBase = self.activeEnergyBurned > 0 ? self.activeEnergyBurned : self.calculatedStepCalories
            self.activeEnergyBurned = currentBase + activeEnergyBurned
        }
        
        // «Последняя тренировка» — только если эта запись и вправду самая свежая (при импорте истории — нет)
        if self.workoutHistory.first?.id == record.id {
            let dateStr = AppDateHelper.dayMonth(from: startDate)
            self.lastWorkoutString = "\(durationMinutes) мин — \(activityType)\n(\(dateStr))"
        }
        
        let xp = WorkoutRewardPolicy.xp(awardsXP: awardsXP, isNewRecord: true)
        if xp > 0 {
            GamificationManager.shared.addXP(xp, reason: "Завершена тренировка \(activityType)")
        }
        saveLocalData()
        syncWidgetsData(force: true)
        
        // Запись в HKHealthStore
        writeWorkoutToHealthStore(
            activityType: activityType,
            startDate: startDate,
            endDate: endDate,
            activeEnergyBurned: activeEnergyBurned,
            distance: distance
        )
        return true
    }
    
    /// Только запись тренировки в Apple Health: без истории приложения, калорий дня и опыта.
    /// Нужна импорту старых тренировок из файла: они уже добавлены в историю с исходными датами.
    public func writeWorkoutToHealthStore(activityType: String, startDate: Date, endDate: Date, activeEnergyBurned: Double, distance: Double) {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let hkType = mapStringToHKWorkoutActivityType(activityType)
        let energyQty = HKQuantity(unit: .kilocalorie(), doubleValue: activeEnergyBurned)
        let distQty = distance > 0 ? HKQuantity(unit: .meter(), doubleValue: distance) : nil
        
        let workout = HKWorkout(
            activityType: hkType,
            start: startDate,
            end: endDate,
            duration: endDate.timeIntervalSince(startDate),
            totalEnergyBurned: energyQty,
            totalDistance: distQty,
            device: HKDevice.local(),
            metadata: ["App": "Forma", "WorkoutName": activityType]
        )
        
        healthStore.save(workout) { _, _ in }
    }
    
    public func addWeight(weightInKg: Double, date: Date = Date(), timeOfDay: String? = nil, note: String? = nil) {
        let record = WeightRecord(date: date, weight: weightInKg, timeOfDay: timeOfDay, note: note)
        self.weightHistory.append(record)
        self.weightHistory.sort(by: { $0.date < $1.date })
        
        if let last = self.weightHistory.last {
            self.currentWeight = last.weight
        } else {
            self.currentWeight = weightInKg
        }
        
        if weightHistory.count >= 2 {
            let prev = weightHistory[weightHistory.count - 2].weight
            let diff = self.currentWeight - prev
            if diff > 0.1 { self.weightTrend = .up }
            else if diff < -0.1 { self.weightTrend = .down }
            else { self.weightTrend = .stable }
        }
        UserDefaults.standard.set(self.currentWeight, forKey: "user_weight")
        UserDefaults.standard.set(self.currentWeight, forKey: "health_user_weight")
        saveLocalData()
        
        guard HKHealthStore.isHealthDataAvailable(),
              let weightType = HKQuantityType.quantityType(forIdentifier: .bodyMass) else { return }
        
        let qty = HKQuantity(unit: .gramUnit(with: .kilo), doubleValue: weightInKg)
        let sample = HKQuantitySample(type: weightType, quantity: qty, start: date, end: date)
        healthStore.save(sample) { _, _ in }
    }
    
    public func addWeight(weight: Double) {
        addWeight(weightInKg: weight, date: Date())
    }
    
    public func deleteWeightRecord(id: UUID) {
        self.weightHistory.removeAll(where: { $0.id == id })
        if let last = self.weightHistory.last {
            self.currentWeight = last.weight
        } else {
            self.currentWeight = 0.0
        }
        
        if weightHistory.count >= 2 {
            let prev = weightHistory[weightHistory.count - 2].weight
            let diff = self.currentWeight - prev
            if diff > 0.1 { self.weightTrend = .up }
            else if diff < -0.1 { self.weightTrend = .down }
            else { self.weightTrend = .stable }
        } else {
            self.weightTrend = .stable
        }
        saveLocalData()
    }
    
    // MARK: - Трекинг воды и напитков
    public func logWaterDirectly(milliliters: Double) {
        addBeverage(type: .water, volumeMl: milliliters)
    }
    
    public func addWater(milliliters: Double) {
        addBeverage(type: .water, volumeMl: milliliters)
    }
    
    public func addWater(amount: Double) {
        addBeverage(type: .water, volumeMl: amount)
    }
    
    /// Уменьшить количество выпитой воды (при случайном/ошибочном добавлении)
    public func reduceWater(volumeMl: Double) {
        guard volumeMl > 0, self.waterConsumedToday > 0 else { return }
        let amountToRemove = min(self.waterConsumedToday, volumeMl)
        
        var remaining = amountToRemove
        for i in (0..<loggedBeveragesToday.count).reversed() {
            guard remaining > 0 else { break }
            if loggedBeveragesToday[i].beverageType == .water {
                let recVol = loggedBeveragesToday[i].volumeMl
                if recVol <= remaining {
                    remaining -= recVol
                    loggedBeveragesToday.remove(at: i)
                } else {
                    loggedBeveragesToday[i].volumeMl -= remaining
                    loggedBeveragesToday[i].effectiveHydrationMl = loggedBeveragesToday[i].volumeMl * loggedBeveragesToday[i].beverageType.hydrationFactor
                    remaining = 0
                }
            }
        }
        
        self.waterConsumedToday = max(0.0, self.waterConsumedToday - amountToRemove)
        saveLocalData()
        
        HydrationLiveActivityManager.shared.syncHydrationLiveActivity(
            consumed: self.waterConsumed,
            goal: self.dynamicWaterGoal,
            lastBeverage: self.loggedBeveragesToday.last,
            activeCaffeineMg: self.caffeineActiveInBloodMg,
            sleepCutoffDate: self.caffeineSleepCutoffDate,
            needsCaffeineCompensation: self.needsCaffeineWaterCompensation
        )
    }
    
    public func addBeverage(type: BeverageType, volumeMl: Double, customCalories: Double? = nil, customName: String? = nil) {
        let record = LoggedBeverageRecord(
            beverageType: type,
            volumeMl: volumeMl,
            effectiveHydrationMl: volumeMl * type.hydrationFactor,
            calories: customCalories ?? ((volumeMl / 100.0) * type.defaultCaloriesPer100ml),
            date: Date(),
            customName: customName
        )
        self.loggedBeveragesToday.append(record)
        
        // Пересчитываем эффективный объем гидратации
        recalculateTodayWaterTotals()
        
        // Если напиток калорийный, добавляем его в дневную калорийность и рацион
        if record.calories > 0 {
            self.caloriesConsumedToday += record.calories
            let mealRecord = LoggedMealRecord(
                name: "\(type.emoji) \(record.displayName)",
                calories: record.calories,
                protein: type == .milk ? (volumeMl * 0.032) : 0,
                fat: type == .milk ? (volumeMl * 0.025) : 0,
                carbs: (type == .soda || type == .juice) ? (volumeMl * 0.11) : (type == .milk ? (volumeMl * 0.047) : 0),
                weightGrams: volumeMl,
                category: .snack,
                date: Date(),
                emoji: type.emoji
            )
            self.loggedMealsToday.append(mealRecord)
        }
        
        saveLocalData()
        
        // Синхронизация с Live Activity & Dynamic Island
        HydrationLiveActivityManager.shared.syncHydrationLiveActivity(
            consumed: self.waterConsumed,
            goal: self.dynamicWaterGoal,
            lastBeverage: record,
            activeCaffeineMg: self.caffeineActiveInBloodMg,
            sleepCutoffDate: self.caffeineSleepCutoffDate,
            needsCaffeineCompensation: self.needsCaffeineWaterCompensation
        )
        
        // Умное напоминание о кофеине/паузе
        FormaNotificationManager.shared.scheduleAdaptiveDehydrationNotification(
            hasUncompensatedCaffeine: self.needsCaffeineWaterCompensation,
            hoursSinceLastDrink: 0.0
        )
        
        // Синхронизация с HealthKit
        guard HKHealthStore.isHealthDataAvailable(),
              let waterType = HKQuantityType.quantityType(forIdentifier: .dietaryWater) else { return }
        
        let qty = HKQuantity(unit: .literUnit(with: .milli), doubleValue: record.effectiveHydrationMl)
        let sample = HKQuantitySample(type: waterType, quantity: qty, start: Date(), end: Date())
        healthStore.save(sample) { _, _ in }
        
        // Синхронизация кофеина с HealthKit
        if record.caffeineMg > 0,
           let caffeineType = HKQuantityType.quantityType(forIdentifier: .dietaryCaffeine) {
            let caffeineQty = HKQuantity(unit: .gramUnit(with: .milli), doubleValue: record.caffeineMg)
            let caffeineSample = HKQuantitySample(type: caffeineType, quantity: caffeineQty, start: Date(), end: Date())
            healthStore.save(caffeineSample) { _, _ in }
        }
    }
    
    /// Запись объема жидкости и кофеина напитка без дублирования калорий (когда КБЖУ уже записаны в блюдо)
    public func logBeverageFluidOnly(type: BeverageType, volumeMl: Double, customName: String? = nil) {
        let record = LoggedBeverageRecord(
            beverageType: type,
            volumeMl: volumeMl,
            effectiveHydrationMl: volumeMl * type.hydrationFactor,
            calories: 0.0,
            date: Date(),
            customName: customName
        )
        self.loggedBeveragesToday.append(record)
        recalculateTodayWaterTotals()
        saveLocalData()
        
        // Синхронизация с Live Activity & Dynamic Island
        HydrationLiveActivityManager.shared.syncHydrationLiveActivity(
            consumed: self.waterConsumed,
            goal: self.dynamicWaterGoal,
            lastBeverage: record,
            activeCaffeineMg: self.caffeineActiveInBloodMg,
            sleepCutoffDate: self.caffeineSleepCutoffDate,
            needsCaffeineCompensation: self.needsCaffeineWaterCompensation
        )
        
        // Синхронизация с HealthKit (вода)
        if HKHealthStore.isHealthDataAvailable(),
           let waterType = HKQuantityType.quantityType(forIdentifier: .dietaryWater) {
            let qty = HKQuantity(unit: .literUnit(with: .milli), doubleValue: record.effectiveHydrationMl)
            let sample = HKQuantitySample(type: waterType, quantity: qty, start: Date(), end: Date())
            healthStore.save(sample) { _, _ in }
        }
        
        // Синхронизация кофеина с HealthKit
        if record.caffeineMg > 0,
           HKHealthStore.isHealthDataAvailable(),
           let caffeineType = HKQuantityType.quantityType(forIdentifier: .dietaryCaffeine) {
            let caffeineQty = HKQuantity(unit: .gramUnit(with: .milli), doubleValue: record.caffeineMg)
            let caffeineSample = HKQuantitySample(type: caffeineType, quantity: caffeineQty, start: Date(), end: Date())
            healthStore.save(caffeineSample) { _, _ in }
        }
    }
    
    /// Вылить воду из стакана (интерактивная физика наклона)
    public func spillWater(amountMl: Double, flushImmediately: Bool = true) {
        guard self.waterConsumedToday > 0, amountMl > 0 else { return }
        let actualSpill = min(self.waterConsumedToday, amountMl)
        self.waterConsumedToday = max(0.0, self.waterConsumedToday - actualSpill)
        self.sessionSpilledWaterMl += actualSpill
        
        if flushImmediately {
            saveLocalData()
            
            HydrationLiveActivityManager.shared.syncHydrationLiveActivity(
                consumed: self.waterConsumed,
                goal: self.dynamicWaterGoal,
                lastBeverage: self.loggedBeveragesToday.last,
                activeCaffeineMg: self.caffeineActiveInBloodMg,
                sleepCutoffDate: self.caffeineSleepCutoffDate,
                needsCaffeineCompensation: self.needsCaffeineWaterCompensation
            )
        }
    }
    
    /// Восстановить вылитую воду обратно
    public func restoreSpilledWater() {
        guard sessionSpilledWaterMl > 0 else { return }
        self.waterConsumedToday += sessionSpilledWaterMl
        self.sessionSpilledWaterMl = 0.0
        saveLocalData()
        
        HydrationLiveActivityManager.shared.syncHydrationLiveActivity(
            consumed: self.waterConsumed,
            goal: self.dynamicWaterGoal,
            lastBeverage: self.loggedBeveragesToday.last,
            activeCaffeineMg: self.caffeineActiveInBloodMg,
            sleepCutoffDate: self.caffeineSleepCutoffDate,
            needsCaffeineCompensation: self.needsCaffeineWaterCompensation
        )
    }
    
    public func deleteBeverage(id: UUID) {
        guard let record = loggedBeveragesToday.first(where: { $0.id == id }) else { return }
        self.loggedBeveragesToday.removeAll(where: { $0.id == id })
        recalculateTodayWaterTotals()
        
        if record.calories > 0 {
            self.caloriesConsumedToday = max(0, self.caloriesConsumedToday - record.calories)
            self.loggedMealsToday.removeAll(where: { $0.name.contains(record.displayName) })
        }
        saveLocalData()
        
        HydrationLiveActivityManager.shared.syncHydrationLiveActivity(
            consumed: self.waterConsumed,
            goal: self.dynamicWaterGoal,
            lastBeverage: self.loggedBeveragesToday.last,
            activeCaffeineMg: self.caffeineActiveInBloodMg,
            sleepCutoffDate: self.caffeineSleepCutoffDate,
            needsCaffeineCompensation: self.needsCaffeineWaterCompensation
        )
    }
    
    public func recalculateTodayWaterTotals() {
        let todayBeverages = loggedBeveragesToday.filter { Calendar.current.isDateInToday($0.date) }
        if !todayBeverages.isEmpty {
            self.waterConsumedToday = todayBeverages.reduce(0.0) { $0 + $1.effectiveHydrationMl }
        } else {
            let defaults = UserDefaults.standard
            self.waterConsumedToday = defaults.double(forKey: "water_consumed_\(todayKey)")
        }
    }
    
    public func resetWater() {
        // Очищаем напитки и воду
        let totalCalsFromBeverages = loggedBeveragesToday.reduce(0.0) { $0 + $1.calories }
        if totalCalsFromBeverages > 0 {
            self.caloriesConsumedToday = max(0, self.caloriesConsumedToday - totalCalsFromBeverages)
            for bev in loggedBeveragesToday where bev.calories > 0 {
                self.loggedMealsToday.removeAll(where: { $0.name.contains(bev.displayName) })
            }
        }
        self.loggedBeveragesToday.removeAll()
        self.waterConsumedToday = 0.0
        saveLocalData()
        HydrationLiveActivityManager.shared.endLiveActivity()
    }
    
    public func logNutritionDirectly(calories: Double, protein: Double = 0, fat: Double = 0, carbs: Double = 0, fiber: Double = 0, sugar: Double = 0, sodium: Double = 0) {
        self.caloriesConsumedToday += calories
        self.proteinConsumedToday += protein
        self.fatConsumedToday += fat
        self.carbsConsumedToday += carbs
        self.fiberConsumedToday += fiber
        self.sugarConsumedToday += sugar
        self.sodiumConsumedToday += sodium
        
        let newRecord = DailyNutritionRecord(dateString: todayKey, calories: caloriesConsumedToday)
        if let idx = self.nutritionHistory.firstIndex(where: { $0.dateString == todayKey }) {
            self.nutritionHistory[idx] = newRecord
        } else {
            self.nutritionHistory.append(newRecord)
        }
        saveLocalData()
    }
    
    /// Добавление блюда в дневник питания за сегодня и HealthKit
    public func addLoggedMeal(_ meal: LoggedMealRecord) {
        self.loggedMealsToday.append(meal)
        
        // Поддерживаем недавнюю историю приемов пищи (до 50 записей)
        if let idx = self.recentMealRecords.firstIndex(where: { $0.id == meal.id }) {
            self.recentMealRecords[idx] = meal
        } else {
            self.recentMealRecords.append(meal)
        }
        if self.recentMealRecords.count > 50 {
            self.recentMealRecords = Array(self.recentMealRecords.suffix(50))
        }
        
        recalculateTodayNutritionTotals()
        saveLocalData()
        
        guard HKHealthStore.isHealthDataAvailable() else { return }
        var samples: [HKQuantitySample] = []
        let now = meal.date
        
        if meal.calories > 0, let calType = HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed) {
            let q = HKQuantity(unit: .kilocalorie(), doubleValue: meal.calories)
            samples.append(HKQuantitySample(type: calType, quantity: q, start: now, end: now, metadata: ["Meal": meal.name]))
        }
        if meal.protein > 0, let protType = HKQuantityType.quantityType(forIdentifier: .dietaryProtein) {
            let q = HKQuantity(unit: .gram(), doubleValue: meal.protein)
            samples.append(HKQuantitySample(type: protType, quantity: q, start: now, end: now))
        }
        if meal.fat > 0, let fatType = HKQuantityType.quantityType(forIdentifier: .dietaryFatTotal) {
            let q = HKQuantity(unit: .gram(), doubleValue: meal.fat)
            samples.append(HKQuantitySample(type: fatType, quantity: q, start: now, end: now))
        }
        if meal.carbs > 0, let carbsType = HKQuantityType.quantityType(forIdentifier: .dietaryCarbohydrates) {
            let q = HKQuantity(unit: .gram(), doubleValue: meal.carbs)
            samples.append(HKQuantitySample(type: carbsType, quantity: q, start: now, end: now))
        }
        if let fib = meal.fiber, fib > 0, let fibType = HKQuantityType.quantityType(forIdentifier: .dietaryFiber) {
            let q = HKQuantity(unit: .gram(), doubleValue: fib)
            samples.append(HKQuantitySample(type: fibType, quantity: q, start: now, end: now))
        }
        if let sug = meal.sugar, sug > 0, let sugType = HKQuantityType.quantityType(forIdentifier: .dietarySugar) {
            let q = HKQuantity(unit: .gram(), doubleValue: sug)
            samples.append(HKQuantitySample(type: sugType, quantity: q, start: now, end: now))
        }
        if let sod = meal.sodium, sod > 0, let sodType = HKQuantityType.quantityType(forIdentifier: .dietarySodium) {
            let q = HKQuantity(unit: .gramUnit(with: .milli), doubleValue: sod)
            samples.append(HKQuantitySample(type: sodType, quantity: q, start: now, end: now))
        }
        
        if !samples.isEmpty {
            healthStore.save(samples) { success, error in
                if let error = error {
                    print("[HealthKit] Error saving logged meal samples: \(error)")
                }
            }
        }
    }
    
    /// Удаление блюда из дневника питания за сегодня
    public func deleteLoggedMeal(id: UUID) {
        self.loggedMealsToday.removeAll(where: { $0.id == id })
        self.recentMealRecords.removeAll(where: { $0.id == id })
        recalculateTodayNutritionTotals()
        saveLocalData()
    }
    
    /// Очистка всех блюд за сегодня
    public func clearTodayMeals() {
        let todayIds = Set(loggedMealsToday.map { $0.id })
        self.loggedMealsToday.removeAll()
        self.recentMealRecords.removeAll(where: { todayIds.contains($0.id) })
        recalculateTodayNutritionTotals()
        saveLocalData()
    }
    
    private func recalculateTodayNutritionTotals() {
        // Учитываем строго блюда сегодняшнего дня, чтобы вчерашние не суммировались
        let todayMeals = loggedMealsToday.filter { Calendar.current.isDateInToday($0.date) }
        if !todayMeals.isEmpty {
            self.caloriesConsumedToday = todayMeals.reduce(0.0) { $0 + $1.calories }
            self.proteinConsumedToday = todayMeals.reduce(0.0) { $0 + $1.protein }
            self.fatConsumedToday = todayMeals.reduce(0.0) { $0 + $1.fat }
            self.carbsConsumedToday = todayMeals.reduce(0.0) { $0 + $1.carbs }
            self.fiberConsumedToday = todayMeals.reduce(0.0) { $0 + ($1.fiber ?? 0.0) }
            self.sugarConsumedToday = todayMeals.reduce(0.0) { $0 + ($1.sugar ?? 0.0) }
            self.sodiumConsumedToday = todayMeals.reduce(0.0) { $0 + ($1.sodium ?? 0.0) }
        } else {
            self.caloriesConsumedToday = 0.0
            self.proteinConsumedToday = 0.0
            self.fatConsumedToday = 0.0
            self.carbsConsumedToday = 0.0
            self.fiberConsumedToday = 0.0
            self.sugarConsumedToday = 0.0
            self.sodiumConsumedToday = 0.0
        }
        
        let newRecord = DailyNutritionRecord(dateString: todayKey, calories: caloriesConsumedToday)
        if let idx = self.nutritionHistory.firstIndex(where: { $0.dateString == todayKey }) {
            self.nutritionHistory[idx] = newRecord
        } else {
            self.nutritionHistory.append(newRecord)
        }
    }
    
    public func addDietaryNutrition(calories: Double, protein: Double = 0, fat: Double = 0, carbs: Double = 0, fiber: Double? = nil, sugar: Double? = nil, sodium: Double? = nil, mealName: String = "") {
        logNutritionDirectly(calories: calories, protein: protein, fat: fat, carbs: carbs, fiber: fiber ?? 0, sugar: sugar ?? 0, sodium: sodium ?? 0)
        
        guard HKHealthStore.isHealthDataAvailable() else { return }
        var samples: [HKQuantitySample] = []
        let now = Date()
        
        if let calType = HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed), calories > 0 {
            let q = HKQuantity(unit: .kilocalorie(), doubleValue: calories)
            samples.append(HKQuantitySample(type: calType, quantity: q, start: now, end: now, metadata: ["Meal": mealName]))
        }
        if let protType = HKQuantityType.quantityType(forIdentifier: .dietaryProtein), protein > 0 {
            let q = HKQuantity(unit: .gram(), doubleValue: protein)
            samples.append(HKQuantitySample(type: protType, quantity: q, start: now, end: now))
        }
        if let fatType = HKQuantityType.quantityType(forIdentifier: .dietaryFatTotal), fat > 0 {
            let q = HKQuantity(unit: .gram(), doubleValue: fat)
            samples.append(HKQuantitySample(type: fatType, quantity: q, start: now, end: now))
        }
        if let carbsType = HKQuantityType.quantityType(forIdentifier: .dietaryCarbohydrates), carbs > 0 {
            let q = HKQuantity(unit: .gram(), doubleValue: carbs)
            samples.append(HKQuantitySample(type: carbsType, quantity: q, start: now, end: now))
        }
        if let fib = fiber, fib > 0, let fiberType = HKQuantityType.quantityType(forIdentifier: .dietaryFiber) {
            let q = HKQuantity(unit: .gram(), doubleValue: fib)
            samples.append(HKQuantitySample(type: fiberType, quantity: q, start: now, end: now))
        }
        if let sug = sugar, sug > 0, let sugarType = HKQuantityType.quantityType(forIdentifier: .dietarySugar) {
            let q = HKQuantity(unit: .gram(), doubleValue: sug)
            samples.append(HKQuantitySample(type: sugarType, quantity: q, start: now, end: now))
        }
        if let sod = sodium, sod > 0, let sodiumType = HKQuantityType.quantityType(forIdentifier: .dietarySodium) {
            let q = HKQuantity(unit: .gramUnit(with: .milli), doubleValue: sod)
            samples.append(HKQuantitySample(type: sodiumType, quantity: q, start: now, end: now))
        }
        
        if !samples.isEmpty {
            healthStore.save(samples) { _, _ in }
        }
    }
    
    public func addSleepRecord(hours: Double, deepHours: Double = 0.0, startDate: Date = Date(), endDate: Date = Date()) {
        guard HKHealthStore.isHealthDataAvailable(),
              let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) else { return }
        
        let totalSeconds = max(1800, endDate.timeIntervalSince(startDate))
        var samples: [HKCategorySample] = []
        
        if #available(iOS 16.0, *), deepHours > 0 {
            let deepSec = min(deepHours * 3600.0, totalSeconds * 0.5)
            let remSec = (totalSeconds - deepSec) * 0.3
            let coreSec = max(0, totalSeconds - deepSec - remSec)
            
            let t1 = startDate
            let t2 = t1.addingTimeInterval(deepSec)
            let t3 = t2.addingTimeInterval(remSec)
            let t4 = endDate
            
            samples.append(HKCategorySample(type: sleepType, value: HKCategoryValueSleepAnalysis.asleepDeep.rawValue, start: t1, end: t2))
            if remSec > 0 {
                samples.append(HKCategorySample(type: sleepType, value: HKCategoryValueSleepAnalysis.asleepREM.rawValue, start: t2, end: t3))
            }
            if coreSec > 0 {
                samples.append(HKCategorySample(type: sleepType, value: HKCategoryValueSleepAnalysis.asleepCore.rawValue, start: t3, end: t4))
            }
        } else {
            samples.append(HKCategorySample(type: sleepType, value: HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue, start: startDate, end: endDate))
        }
        
        healthStore.save(samples) { [weak self] success, _ in
            if success {
                Task {
                    await self?.fetchSleepData()
                }
            }
        }
    }
    
    public func addHeartRateSample(bpm: Double) {
        self.latestHeartRate = bpm
        guard HKHealthStore.isHealthDataAvailable(),
              let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return }
        let qty = HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: bpm)
        let sample = HKQuantitySample(type: hrType, quantity: qty, start: Date(), end: Date())
        healthStore.save(sample) { _, _ in }
    }
    
    public func addHeartRateSample(bpm: Int) {
        addHeartRateSample(bpm: Double(bpm))
    }
    
    private var liveHRQuery: HKAnchoredObjectQuery?
    private var liveHRTimer: Timer?
    
    public func startLiveHeartRateSession() {
        self.isLiveHeartRateActive = true
        self.liveHeartRate = latestHeartRate > 0 ? latestHeartRate : 0.0
        
        let startImpact = UINotificationFeedbackGenerator()
        startImpact.notificationOccurred(.success)
        
        // 1. Потоковый слушатель сэмплов из Apple Watch, AirPods Pro и внешних Bluetooth-пульсометров
        if HKHealthStore.isHealthDataAvailable(),
           let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) {
            let predicate = HKQuery.predicateForSamples(withStart: Date(), end: nil, options: .strictStartDate)
            let query = HKAnchoredObjectQuery(type: hrType, predicate: predicate, anchor: nil, limit: HKObjectQueryNoLimit) { [weak self] _, samples, _, _, _ in
                if let samples = samples as? [HKQuantitySample], let last = samples.last {
                    let bpm = last.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                    Task { @MainActor [weak self] in
                        self?.applyLiveBpm(bpm)
                    }
                }
            }
            query.updateHandler = { [weak self] _, samples, _, _, _ in
                if let samples = samples as? [HKQuantitySample], let last = samples.last {
                    let bpm = last.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                    Task { @MainActor [weak self] in
                        self?.applyLiveBpm(bpm)
                    }
                }
            }
            self.liveHRQuery = query
            self.healthStore.execute(query)
        }
        
        // 2. Тактильный метроном ударов сердца в реальном времени
        startHeartbeatLoop()
    }
    
    private func applyLiveBpm(_ bpm: Double) {
        guard self.isLiveHeartRateActive else { return }
        self.liveHeartRate = bpm
        self.latestHeartRate = bpm
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }
    
    private func startHeartbeatLoop() {
        liveHRTimer?.invalidate()
        let bpm = liveHeartRate > 0 ? liveHeartRate : (latestHeartRate > 0 ? latestHeartRate : 70.0)
        let interval = max(0.4, min(1.5, 60.0 / max(40.0, bpm)))
        liveHRTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self, self.isLiveHeartRateActive else { return }
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.75)
        }
    }
    
    public func stopLiveHeartRateSession() {
        self.isLiveHeartRateActive = false
        if let query = liveHRQuery {
            healthStore.stop(query)
            liveHRQuery = nil
        }
        liveHRTimer?.invalidate()
        liveHRTimer = nil
        
        if liveHeartRate > 0 {
            self.latestHeartRate = liveHeartRate
            addHeartRateSample(bpm: liveHeartRate)
        }
        
        let stopImpact = UIImpactFeedbackGenerator(style: .medium)
        stopImpact.impactOccurred()
    }
    
    public func toggleLiveHeartRateSession() {
        if isLiveHeartRateActive {
            stopLiveHeartRateSession()
        } else {
            startLiveHeartRateSession()
        }
    }
    
    public func syncHistoricalStepsFromHealthKit(days: Int = 365) {
        Task {
            await syncFullHistoricalData(daysBack: days)
        }
    }
    
    // MARK: - Запросы по датам
    public func workoutsForDate(_ date: Date) -> [WorkoutRecord] {
        workoutHistory.filter { Calendar.current.isDate($0.date, inSameDayAs: date) }
    }
    
    public func activityForDate(_ date: Date) -> DailyActivitySummary? {
        let key = AppDateHelper.dayKey(for: date)
        
        let dayWorkouts = workoutsForDate(date)
        let workoutCal = dayWorkouts.reduce(0.0) { $0 + $1.caloriesBurned }
        
        if Calendar.current.isDateInToday(date) {
            let steps = max(stepsToday, BackgroundStepManager.shared.stepsToday)
            let baseCal = activeEnergyBurned > 0 ? activeEnergyBurned : (calculatedStepCalories > 0 ? calculatedStepCalories : Double(steps) * 0.04)
            let activeCal = baseCal + workoutCal
            let dist = bestDistanceMetersToday(steps: steps, pedometerMeters: BackgroundStepManager.shared.distanceMeters)
            return DailyActivitySummary(dateKey: key, date: date, steps: steps, distanceMeters: dist, activeCalories: activeCal)
        }
        
        // 1. Проверяем кэшированную запись в оперативной памяти
        if var summary = dailyActivityHistory[key], summary.steps > 0 {
            if workoutCal > 0 && summary.activeCalories < workoutCal {
                summary.activeCalories += workoutCal
            }
            return summary
        }
        
        // 2. Каскадный поиск в UserDefaults (local_steps_\(key) и health_steps_\(key))
        let defaults = UserDefaults.standard
        let localSteps = defaults.integer(forKey: "local_steps_\(key)")
        let healthSteps = defaults.integer(forKey: "health_steps_\(key)")
        let resolvedSteps = max(localSteps, healthSteps)
        
        if resolvedSteps > 0 || !dayWorkouts.isEmpty {
            let savedDist = max(
                defaults.double(forKey: "local_step_distance_\(key)"),
                defaults.double(forKey: "health_distance_\(key)") * 1000.0
            )
            let dist = savedDist > 0 ? savedDist : (Double(resolvedSteps) * 0.75)
            let cal = (Double(resolvedSteps) * 0.04) + workoutCal
            let summary = DailyActivitySummary(dateKey: key, date: date, steps: resolvedSteps, distanceMeters: dist, activeCalories: cal)
            
            // Кэшируем для последующих вызовов
            self.dailyActivityHistory[key] = summary
            return summary
        }
        
        return dailyActivityHistory[key]
    }
    
    private var stepsMemoryCache: [String: Int] = [:]
    
    public func stepsForDate(_ date: Date) -> Int {
        if Calendar.current.isDateInToday(date) {
            return max(stepsToday, BackgroundStepManager.shared.stepsToday)
        }
        let key = AppDateHelper.dayKey(for: date)
        
        if let fast = stepsMemoryCache[key] {
            return fast
        }
        
        if let cached = dailyActivityHistory[key], cached.steps > 0 {
            stepsMemoryCache[key] = cached.steps
            return cached.steps
        }
        
        let defaults = UserDefaults.standard
        let localSteps = defaults.integer(forKey: "local_steps_\(key)")
        let healthSteps = defaults.integer(forKey: "health_steps_\(key)")
        let found = max(localSteps, healthSteps)
        stepsMemoryCache[key] = found
        return found
    }
    
    /// Обновляет недельный массив `weeklySteps` из актуальной истории шагов за последние 7 дней
    public func refreshWeeklyStepsFromHistory() {
        let calendar = Calendar.current
        let now = Date()
        
        var items: [WeeklyStepsData] = []
        for i in (0..<7).reversed() {
            if let date = calendar.date(byAdding: .day, value: -i, to: now) {
                let dayName = AppDateHelper.dayOfWeekShort(from: date)
                let steps = stepsForDate(date)
                items.append(WeeklyStepsData(day: dayName, steps: steps))
            }
        }
        if !items.isEmpty {
            self.weeklySteps = items
        }
    }
    
    // MARK: - Локальное сохранение и загрузка
    private var isLocalDataLoaded: Bool = false
    public func loadLocalData() {
        guard !isLocalDataLoaded else { return }
        isLocalDataLoaded = true
        
        let defaults = UserDefaults.standard
        let currentKey = todayKey
        
        if defaults.object(forKey: "health_steps_\(currentKey)") != nil {
            self.stepsToday = defaults.integer(forKey: "health_steps_\(currentKey)")
        } else {
            self.stepsToday = 0
        }
        
        self.stepDistanceKm = defaults.double(forKey: "health_distance_\(currentKey)")
        if self.stepDistanceKm == 0 && self.stepsToday > 0 {
            self.stepDistanceKm = (Double(self.stepsToday) * 0.75) / 1000.0
        }
        
        self.todayFloors = defaults.integer(forKey: "health_floors_\(currentKey)")
        
        if let data = defaults.data(forKey: "health_logged_meals_\(currentKey)"),
           let meals = try? JSONDecoder().decode([LoggedMealRecord].self, from: data) {
            // Фильтруем строго блюда сегодняшнего дня, чтобы вчерашние не сохранялись в текущем дне
            self.loggedMealsToday = meals.filter { Calendar.current.isDateInToday($0.date) }
        } else {
            self.loggedMealsToday = []
        }
        
        if let data = defaults.data(forKey: "health_recent_meals_history"),
           let recents = try? JSONDecoder().decode([LoggedMealRecord].self, from: data) {
            self.recentMealRecords = recents
        } else {
            self.recentMealRecords = self.loggedMealsToday
        }
        
        if let data = defaults.data(forKey: "health_logged_beverages_\(currentKey)"),
           let bevs = try? JSONDecoder().decode([LoggedBeverageRecord].self, from: data) {
            // Фильтруем строго напитки сегодняшнего дня
            self.loggedBeveragesToday = bevs.filter { Calendar.current.isDateInToday($0.date) }
        } else {
            self.loggedBeveragesToday = []
        }
        
        // Калории и макронутриенты рассчитываются строго из блюд сегодняшнего дня,
        // предотвращая суммирование вчерашних калорий с сегодняшними
        if !self.loggedMealsToday.isEmpty {
            self.caloriesConsumedToday = self.loggedMealsToday.reduce(0.0) { $0 + $1.calories }
            self.proteinConsumedToday = self.loggedMealsToday.reduce(0.0) { $0 + $1.protein }
            self.fatConsumedToday = self.loggedMealsToday.reduce(0.0) { $0 + $1.fat }
            self.carbsConsumedToday = self.loggedMealsToday.reduce(0.0) { $0 + $1.carbs }
            self.fiberConsumedToday = self.loggedMealsToday.reduce(0.0) { $0 + ($1.fiber ?? 0.0) }
            self.sugarConsumedToday = self.loggedMealsToday.reduce(0.0) { $0 + ($1.sugar ?? 0.0) }
            self.sodiumConsumedToday = self.loggedMealsToday.reduce(0.0) { $0 + ($1.sodium ?? 0.0) }
        } else {
            self.caloriesConsumedToday = 0.0
            self.proteinConsumedToday = 0.0
            self.fatConsumedToday = 0.0
            self.carbsConsumedToday = 0.0
            self.fiberConsumedToday = 0.0
            self.sugarConsumedToday = 0.0
            self.sodiumConsumedToday = 0.0
        }
        
        // Вода рассчитывается строго из напитков сегодняшнего дня
        if !self.loggedBeveragesToday.isEmpty {
            self.waterConsumedToday = self.loggedBeveragesToday.reduce(0.0) { $0 + $1.effectiveHydrationMl }
        } else {
            self.waterConsumedToday = defaults.double(forKey: "water_consumed_\(currentKey)")
        }
        
        let savedWaterGoal = defaults.double(forKey: "health_water_goal") > 0 ? defaults.double(forKey: "health_water_goal") : defaults.double(forKey: "local_water_goal")
        if savedWaterGoal > 0 {
            self.waterGoal = savedWaterGoal
        }
        if defaults.object(forKey: "is_adaptive_water_goal_enabled") != nil {
            self.isAdaptiveWaterGoalEnabled = defaults.bool(forKey: "is_adaptive_water_goal_enabled")
        }
        if defaults.double(forKey: "health_user_weight") > 0 {
            self.currentWeight = defaults.double(forKey: "health_user_weight")
        } else if defaults.double(forKey: "user_weight") > 0 {
            self.currentWeight = defaults.double(forKey: "user_weight")
        }
        if defaults.double(forKey: "health_sleep_\(todayKey)") > 0 {
            self.todaySleepHours = defaults.double(forKey: "health_sleep_\(todayKey)")
        }
        
        if let data = defaults.data(forKey: "health_workout_history"),
           let workouts = try? JSONDecoder().decode([WorkoutRecord].self, from: data) {
            self.workoutHistory = workouts
            if let last = workouts.first {
                let dateStr = AppDateHelper.dayMonth(from: last.date)
                self.lastWorkoutString = "\(last.durationMinutes) мин — \(last.type)\n(\(dateStr))"
            }
        }
        
        if let data = defaults.data(forKey: "health_weight_history"),
           let weights = try? JSONDecoder().decode([WeightRecord].self, from: data) {
            self.weightHistory = weights
            if let last = weights.last {
                self.currentWeight = last.weight
            }
        }
        
        if let data = defaults.data(forKey: "health_daily_activity_history"),
           let activity = try? JSONDecoder().decode([String: DailyActivitySummary].self, from: data) {
            self.dailyActivityHistory = activity
        }
        
        if let data = defaults.data(forKey: "health_nutrition_history"),
           let nutrition = try? JSONDecoder().decode([DailyNutritionRecord].self, from: data) {
            self.nutritionHistory = nutrition
        }
        
        if let data = defaults.data(forKey: "health_weekly_steps"),
           let weekly = try? JSONDecoder().decode([WeeklyStepsData].self, from: data) {
            self.weeklySteps = weekly
        } else {
            generateDefaultWeeklySteps()
        }
        
        refreshWeeklyStepsFromHistory()
    }
    
    private var pendingSaveTask: Task<Void, Never>? = nil
    
    /// Оптимизированное сохранение с дебаунсом тяжелых архивов O(1) и мгновенным сбросом примитивов
    public func saveLocalData() {
        if activeTrackingDayKey != todayKey {
            checkAndHandleDayRollover()
        }
        let defaults = UserDefaults.standard
        defaults.set(stepsToday, forKey: "health_steps_\(todayKey)")
        defaults.set(stepDistanceKm, forKey: "health_distance_\(todayKey)")
        defaults.set(todayFloors, forKey: "health_floors_\(todayKey)")
        defaults.set(waterConsumedToday, forKey: "water_consumed_\(todayKey)")
        defaults.set(waterGoal, forKey: "health_water_goal")
        defaults.set(waterGoal, forKey: "local_water_goal")
        defaults.set(isAdaptiveWaterGoalEnabled, forKey: "is_adaptive_water_goal_enabled")
        if let shared = UserDefaults(suiteName: FormaWidgetDataManager.appGroupId) {
            shared.set(waterConsumedToday, forKey: "w_water_consumed")
            shared.set(effectiveWaterGoal, forKey: "w_water_goal")
            shared.set(waterGoal, forKey: "health_water_goal")
            shared.set(isAdaptiveWaterGoalEnabled, forKey: "is_adaptive_water_goal_enabled")
        }
        defaults.set(caloriesConsumedToday, forKey: "nutrition_calories_\(todayKey)")
        defaults.set(proteinConsumedToday, forKey: "nutrition_protein_\(todayKey)")
        defaults.set(fatConsumedToday, forKey: "nutrition_fat_\(todayKey)")
        defaults.set(carbsConsumedToday, forKey: "nutrition_carbs_\(todayKey)")
        defaults.set(fiberConsumedToday, forKey: "nutrition_fiber_\(todayKey)")
        defaults.set(sugarConsumedToday, forKey: "nutrition_sugar_\(todayKey)")
        defaults.set(sodiumConsumedToday, forKey: "nutrition_sodium_\(todayKey)")
        defaults.set(currentWeight, forKey: "health_user_weight")
        if currentWeight > 0 {
            defaults.set(currentWeight, forKey: "user_weight")
        }
        defaults.set(todaySleepHours, forKey: "health_sleep_\(todayKey)")
        
        // Синхронизируем активность текущего дня в dailyActivityHistory перед записью
        let curSteps = max(stepsToday, BackgroundStepManager.shared.stepsToday)
        if curSteps > 0 {
            let curDist = max(stepDistanceKm * 1000.0, BackgroundStepManager.shared.distanceMeters, Double(curSteps) * 0.75)
            let dayWorkouts = workoutsForDate(Date())
            let workoutCal = dayWorkouts.reduce(0.0) { $0 + $1.caloriesBurned }
            let curCal = max(activeEnergyBurned, calculatedStepCalories, Double(curSteps) * 0.04) + workoutCal
            dailyActivityHistory[todayKey] = DailyActivitySummary(
                dateKey: todayKey,
                date: Date(),
                steps: curSteps,
                distanceMeters: curDist,
                activeCalories: curCal
            )
        }
        
        // Фоновое асинхронное кодирование тяжелых коллекций с дебаунсом 350 мс
        pendingSaveTask?.cancel()
        let dayKey = todayKey
        let meals = loggedMealsToday
        let recents = recentMealRecords
        let beverages = loggedBeveragesToday
        let workouts = workoutHistory
        let weights = weightHistory
        let activity = dailyActivityHistory
        let nutrition = nutritionHistory
        let weekly = weeklySteps
        
        pendingSaveTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            
            let encoder = JSONEncoder()
            let defs = UserDefaults.standard
            if let encoded = try? encoder.encode(meals) {
                defs.set(encoded, forKey: "health_logged_meals_\(dayKey)")
            }
            if let encoded = try? encoder.encode(recents) {
                defs.set(encoded, forKey: "health_recent_meals_history")
            }
            if let encoded = try? encoder.encode(beverages) {
                defs.set(encoded, forKey: "health_logged_beverages_\(dayKey)")
            }
            if let encoded = try? encoder.encode(workouts) {
                defs.set(encoded, forKey: "health_workout_history")
            }
            if let encoded = try? encoder.encode(weights) {
                defs.set(encoded, forKey: "health_weight_history")
            }
            if let encoded = try? encoder.encode(activity) {
                defs.set(encoded, forKey: "health_daily_activity_history")
            }
            if let encoded = try? encoder.encode(nutrition) {
                defs.set(encoded, forKey: "health_nutrition_history")
            }
            if let encoded = try? encoder.encode(weekly) {
                defs.set(encoded, forKey: "health_weekly_steps")
            }
        }
        
        syncWidgetsData()
    }
    
    /// Гарантированное немедленное сохранение всех архивов при переходе в фон или закрытии приложения
    public func saveLocalDataImmediately() {
        if activeTrackingDayKey != todayKey {
            checkAndHandleDayRollover()
        }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        
        let defaults = UserDefaults.standard
        defaults.set(stepsToday, forKey: "health_steps_\(todayKey)")
        defaults.set(stepDistanceKm, forKey: "health_distance_\(todayKey)")
        defaults.set(todayFloors, forKey: "health_floors_\(todayKey)")
        defaults.set(waterConsumedToday, forKey: "water_consumed_\(todayKey)")
        defaults.set(waterGoal, forKey: "health_water_goal")
        defaults.set(waterGoal, forKey: "local_water_goal")
        defaults.set(isAdaptiveWaterGoalEnabled, forKey: "is_adaptive_water_goal_enabled")
        if let shared = UserDefaults(suiteName: FormaWidgetDataManager.appGroupId) {
            shared.set(waterConsumedToday, forKey: "w_water_consumed")
            shared.set(effectiveWaterGoal, forKey: "w_water_goal")
            shared.set(waterGoal, forKey: "health_water_goal")
            shared.set(isAdaptiveWaterGoalEnabled, forKey: "is_adaptive_water_goal_enabled")
        }
        defaults.set(caloriesConsumedToday, forKey: "nutrition_calories_\(todayKey)")
        defaults.set(proteinConsumedToday, forKey: "nutrition_protein_\(todayKey)")
        defaults.set(fatConsumedToday, forKey: "nutrition_fat_\(todayKey)")
        defaults.set(carbsConsumedToday, forKey: "nutrition_carbs_\(todayKey)")
        defaults.set(fiberConsumedToday, forKey: "nutrition_fiber_\(todayKey)")
        defaults.set(sugarConsumedToday, forKey: "nutrition_sugar_\(todayKey)")
        defaults.set(sodiumConsumedToday, forKey: "nutrition_sodium_\(todayKey)")
        defaults.set(currentWeight, forKey: "health_user_weight")
        if currentWeight > 0 {
            defaults.set(currentWeight, forKey: "user_weight")
        }
        defaults.set(todaySleepHours, forKey: "health_sleep_\(todayKey)")
        
        let encoder = JSONEncoder()
        if let encoded = try? encoder.encode(loggedMealsToday) {
            defaults.set(encoded, forKey: "health_logged_meals_\(todayKey)")
        }
        if let encoded = try? encoder.encode(recentMealRecords) {
            defaults.set(encoded, forKey: "health_recent_meals_history")
        }
        if let encoded = try? encoder.encode(loggedBeveragesToday) {
            defaults.set(encoded, forKey: "health_logged_beverages_\(todayKey)")
        }
        if let encoded = try? encoder.encode(workoutHistory) {
            defaults.set(encoded, forKey: "health_workout_history")
        }
        if let encoded = try? encoder.encode(weightHistory) {
            defaults.set(encoded, forKey: "health_weight_history")
        }
        if let encoded = try? encoder.encode(dailyActivityHistory) {
            defaults.set(encoded, forKey: "health_daily_activity_history")
        }
        if let encoded = try? encoder.encode(nutritionHistory) {
            defaults.set(encoded, forKey: "health_nutrition_history")
        }
        if let encoded = try? encoder.encode(weeklySteps) {
            defaults.set(encoded, forKey: "health_weekly_steps")
        }
        
        syncWidgetsData(force: true)
    }
    
    private var lastWidgetSyncTime: Date = .distantPast
    
    // MARK: - Синхронизация данных виджетов WidgetKit
    public func syncWidgetsData(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastWidgetSyncTime) < 15.0 {
            return
        }
        lastWidgetSyncTime = now
        
        let coach = AICoachManager.shared.currentCoach
        let userWeight = currentWeight > 30 ? currentWeight : 74.5
        let storedTargetWeight = UserDefaults.standard.double(forKey: "user_target_weight")
        let userGoalWeight = storedTargetWeight > 30.0 ? storedTargetWeight : 70.0
        let realSteps = max(stepsToday, BackgroundStepManager.shared.stepsToday)
        let stepCal = Double(realSteps) * ((userWeight / 70.0) * 0.042)
        let realActiveCalories = activeEnergyBurned > 0 ? activeEnergyBurned : max(calculatedStepCalories, stepCal)
        let totalBurned = realActiveCalories + restingEnergySoFar
        let balance = caloriesConsumedToday - totalBurned
        let currentHR = heartRate > 0 ? Int(heartRate) : (latestHeartRate > 0 ? Int(latestHeartRate) : (restingHeartRate > 0 ? Int(restingHeartRate) : 0))
        
        let snapshot = FormaWidgetDataSnapshot(
            stepsToday: realSteps,
            stepGoal: BackgroundStepManager.shared.stepGoal > 0 ? BackgroundStepManager.shared.stepGoal : 10000,
            activeCalories: realActiveCalories,
            activeCaloriesGoal: activeEnergyGoal > 0 ? activeEnergyGoal : 500.0,
            exerciseMinutes: appleExerciseTimeMinutes,
            exerciseMinutesGoal: Int(exerciseGoal > 0 ? exerciseGoal : 30),
            standHours: appleStandHours,
            standHoursGoal: standHoursGoal > 0 ? standHoursGoal : 12,
            currentHeartRate: currentHR,
            waterConsumed: waterConsumedToday,
            waterGoal: effectiveWaterGoal,
            caloriesConsumed: caloriesConsumedToday,
            totalCaloriesBurned: totalBurned,
            energyBalance: balance,
            currentWeight: userWeight,
            targetWeight: userGoalWeight,
            coachId: coach.id.rawValue,
            coachName: coach.name,
            coachAvatarAssetName: coach.avatarAssetName,
            coachBadgeEmoji: coach.badgeEmoji,
            coachAdvice: "Отличный темп активности! Держи ритм, пей воду и не забывай о разминке.",
            lastUpdated: Date()
        )
        
        // Часам нужна и дистанция за день (в снимке виджетов её нет). Без данных «Здоровья» — оценка по шагам,
        // как в советах ИИ по дефициту калорий
        FormaWatchComplicationSync.setDistance(distanceTodayKm > 0 ? distanceTodayKm : Double(realSteps) * 0.00075)
        FormaWidgetDataManager.shared.saveSnapshot(snapshot)
        
        if waterConsumedToday > 0 && HydrationLiveActivityManager.isLiveActivityEnabled {
            HydrationLiveActivityManager.shared.syncHydrationLiveActivity(
                consumed: self.waterConsumed,
                goal: self.effectiveWaterGoal,
                lastBeverage: self.loggedBeveragesToday.last,
                activeCaffeineMg: self.caffeineActiveInBloodMg,
                sleepCutoffDate: self.caffeineSleepCutoffDate,
                needsCaffeineCompensation: self.needsCaffeineWaterCompensation
            )
        }
    }
    
    private func generateDefaultWeeklySteps() {
        let days = ["Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"]
        self.weeklySteps = days.map { day in
            WeeklyStepsData(day: day, steps: 0)
        }
    }
    
    // MARK: - Пакетный импорт данных из CSV
    public func importWorkoutsFromCSV(_ workouts: [WorkoutRecord], saveToHK: Bool = true) async {
        // В Здоровье пишем только те тренировки, которых в истории ещё не было: повторный импорт того же файла
        // иначе создавал бы вторую копию каждой записи в Apple Health
        var knownIdentities = self.workoutHistory.map { $0.identity }
        var fresh: [WorkoutRecord] = []
        for workout in workouts where !WorkoutDuplicateRule.isDuplicate(workout.identity, of: knownIdentities) {
            fresh.append(workout)
            knownIdentities.append(workout.identity)
        }
        
        let combined = self.workoutHistory + workouts
        self.workoutHistory = HealthKitManager.deduplicateWorkouts(combined)
        saveLocalData()
        
        if saveToHK && HKHealthStore.isHealthDataAvailable() && !fresh.isEmpty {
            let _ = await HealthDataCSVManager.shared.writeWorkoutsToHealthKit(fresh)
        }
    }
    
    public func importWeightsFromCSV(_ weights: [WeightRecord], saveToHK: Bool = true) async {
        for w in weights {
            self.weightHistory.append(w)
        }
        self.weightHistory.sort(by: { $0.date < $1.date })
        if let last = self.weightHistory.last {
            self.currentWeight = last.weight
        }
        saveLocalData()
        
        if saveToHK && HKHealthStore.isHealthDataAvailable() {
            let _ = await HealthDataCSVManager.shared.writeWeightsToHealthKit(weights)
        }
    }
    
    public func importActivitiesFromCSV(_ activities: [DailyActivitySummary], saveToHK: Bool = true) async {
        for a in activities {
            self.dailyActivityHistory[a.dateKey] = a
        }
        saveLocalData()
    }
    
    public func importNutritionsFromCSV(_ nutritions: [DailyNutritionRecord], waters: [(date: Date, ml: Double)], saveToHK: Bool = true) async {
        for n in nutritions {
            if let idx = self.nutritionHistory.firstIndex(where: { $0.dateString == n.dateString }) {
                self.nutritionHistory[idx].calories += n.calories
            } else {
                self.nutritionHistory.append(n)
            }
        }
        for w in waters {
            let key = AppDateHelper.dayKey(for: w.date)
            if key == todayKey {
                self.waterConsumedToday += w.ml
            }
        }
        saveLocalData()
    }
    
    public func requestNotificationPermissions() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }
    
    // MARK: - Вспомогательные функции запросов
    private func executeSumQuantityQuery(type: HKQuantityType, unit: HKUnit, predicate: NSPredicate) async -> Double {
        await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate, options: .cumulativeSum) { _, statistics, _ in
                let value = statistics?.sumQuantity()?.doubleValue(for: unit) ?? 0.0
                continuation.resume(returning: value)
            }
            self.healthStore.execute(query)
        }
    }
    
    nonisolated private func mapHKWorkoutTypeToString(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "Бег"
        case .walking: return "Ходьба"
        case .hiking: return "Хайкинг"
        case .cycling: return "Велоспорт"
        case .swimming: return "Плавание"
        case .jumpRope: return "Скакалка"
        case .rowing: return "Гребля"
        case .elliptical: return "Эллипс"
        case .stairClimbing: return "Степпер"
        case .traditionalStrengthTraining: return "Силовая"
        case .functionalStrengthTraining: return "Функциональная"
        case .crossTraining: return "Кроссфит"
        case .highIntensityIntervalTraining: return "HIIT"
        case .boxing: return "Бокс"
        case .martialArts: return "Единоборства"
        case .yoga: return "Йога"
        case .pilates: return "Пилатес"
        case .flexibility: return "Растяжка"
        case .coreTraining: return "Кор"
        case .mindAndBody: return "Дыхание"
        case .soccer: return "Футбол"
        case .basketball: return "Баскетбол"
        case .tennis: return "Теннис"
        case .tableTennis: return "Падел"
        case .badminton: return "Бадминтон"
        case .downhillSkiing, .crossCountrySkiing, .snowboarding: return "Лыжи/Сноуборд"
        default: return "Тренировка"
        }
    }
    
    private func mapStringToHKWorkoutActivityType(_ str: String) -> HKWorkoutActivityType {
        let lower = str.lowercased()
        if lower.contains("бег") || lower.contains("run") { return .running }
        if lower.contains("ходьб") || lower.contains("walk") { return .walking }
        if lower.contains("хайкинг") || lower.contains("гор") || lower.contains("hike") { return .hiking }
        if lower.contains("вело") || lower.contains("cycl") || lower.contains("bike") { return .cycling }
        if lower.contains("плав") || lower.contains("swim") { return .swimming }
        if lower.contains("скакал") || lower.contains("rope") { return .jumpRope }
        if lower.contains("греб") || lower.contains("row") { return .rowing }
        if lower.contains("эллипс") || lower.contains("elliptical") { return .elliptical }
        if lower.contains("степпер") || lower.contains("stair") { return .stairClimbing }
        if lower.contains("hiit") || lower.contains("интервал") { return .highIntensityIntervalTraining }
        if lower.contains("кроссфит") || lower.contains("калистеник") || lower.contains("турник") { return .crossTraining }
        if lower.contains("бокс") || lower.contains("кикбокс") { return .boxing }
        if lower.contains("единоборств") || lower.contains("мма") || lower.contains("martial") { return .martialArts }
        if lower.contains("йог") || lower.contains("yoga") { return .yoga }
        if lower.contains("пилатес") || lower.contains("pilates") { return .pilates }
        if lower.contains("растяжк") || lower.contains("гибкост") || lower.contains("stretch") { return .flexibility }
        if lower.contains("кор") || lower.contains("планк") { return .coreTraining }
        if lower.contains("дыхан") || lower.contains("breath") { return .mindAndBody }
        if lower.contains("футбол") || lower.contains("soccer") { return .soccer }
        if lower.contains("баскетбол") || lower.contains("basketball") { return .basketball }
        if lower.contains("теннис") && !lower.contains("падел") && !lower.contains("настольн") { return .tennis }
        if lower.contains("падел") || lower.contains("настольн") || lower.contains("table tennis") { return .tableTennis }
        if lower.contains("бадминтон") || lower.contains("badminton") { return .badminton }
        if lower.contains("лыж") || lower.contains("сноуборд") || lower.contains("ski") { return .downhillSkiing }
        if lower.contains("сил") || lower.contains("strength") || lower.contains("гантел") || lower.contains("штанга") || lower.contains("отжиман") || lower.contains("приседан") || lower.contains("подтягиван") || lower.contains("берпи") {
            return .traditionalStrengthTraining
        }
        return .functionalStrengthTraining
    }
}
