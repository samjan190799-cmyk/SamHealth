import Foundation
import WatchConnectivity

// MARK: - Данные для виджетов на часах (сторона телефона)
//
// Телефон уже собирает один снимок дня для виджетов экрана «Домой» (`FormaWidgetDataSnapshot`). Тот же снимок,
// в урезанном виде, уходит на часы, где приложение часов кладёт его в общий контейнер для компликаций.
// Часы не опрашивают телефон: данные приходят, когда телефон их записал.

extension FormaWatchSnapshot {
    init(widget snapshot: FormaWidgetDataSnapshot) {
        self.init(
            steps: snapshot.stepsToday,
            stepGoal: snapshot.stepGoal,
            activeCalories: snapshot.activeCalories,
            activeCaloriesGoal: snapshot.activeCaloriesGoal,
            waterMl: snapshot.waterConsumed,
            waterGoalMl: snapshot.waterGoal,
            updatedAt: snapshot.lastUpdated
        )
    }
}

enum FormaWatchComplicationSync {
    private static let queue = DispatchQueue(label: "com.samvel.forma.watch-complication-sync")
    /// Последний снимок дня. Не теряется, если отправить сразу нельзя: уходит, когда сессия поднялась или кончилась пауза
    private static var latest: FormaWatchSnapshot?
    private static var lastSent: FormaWatchSnapshot?
    private static var lastSentAt: Date = .distantPast
    private static var retryScheduled = false
    /// Дистанция за день: в снимке виджетов телефона её нет, поэтому `HealthKitManager` передаёт её отдельно
    private static var currentDistanceKm: Double?

    /// Подключает отправку к сохранению снимка виджетов. Вызывается при каждом запуске процесса,
    /// в том числе фоновом: тогда данные уходят на часы и без открытого приложения.
    static func install() {
        // Сессию связи с часами на телефоне раньше создавали только экраны «Настройки» и «Тренировки».
        // Пока их не открыли, сессия не активировалась, и данные для циферблата не уходили вовсе (нули на часах).
        _ = WatchConnectivityManager.shared
        FormaWidgetDataManager.shared.onSnapshotSaved = { snapshot in
            push(FormaWatchSnapshot(widget: snapshot))
        }
    }

    /// Запоминает снимок как последний и передаёт его часам, как только это возможно
    static func push(_ snapshot: FormaWatchSnapshot) {
        queue.async {
            var withDistance = snapshot
            withDistance.distanceKm = currentDistanceKm
            latest = withDistance
            sendLatest()
        }
    }

    /// Запоминает дистанцию за день; вызывается перед сохранением снимка, поэтому уходит вместе с ним
    static func setDistance(_ km: Double) {
        queue.async { currentDistanceKm = max(0, km) }
    }

    /// Сессия активировалась или на часах поставили приложение: отправляем последний снимок, если он ждёт
    static func resendLatest() {
        queue.async { sendLatest() }
    }

    /// Только на `queue`
    private static func sendLatest() {
        guard let snapshot = latest, WCSession.isSupported() else { return }
        let session = WCSession.default
        // Пока сессия не активна (первые секунды после запуска), снимок ждёт в `latest` до `resendLatest()`
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        if let previous = lastSent, !snapshot.differsEnoughToSend(from: previous) { return }

        let now = Date()
        let sinceLastSend = now.timeIntervalSince(lastSentAt)
        guard sinceLastSend >= 60 else {
            // Не чаще раза в минуту; последнее изменение (например, стакан воды) уйдёт, когда пауза кончится
            scheduleRetry(after: 60 - sinceLastSend)
            return
        }

        if session.isComplicationEnabled, session.remainingComplicationUserInfoTransfers > 0 {
            // Особая очередь для компликаций: будит приложение часов сразу, но передач ограниченное число в сутки
            session.transferCurrentComplicationUserInfo(snapshot.payload)
        } else {
            // Компликации на циферблате нет или лимит исчерпан: обычная очередь, прежние неотправленные снимки
            // отменяем, чтобы в ней всегда лежал один, самый свежий
            for transfer in session.outstandingUserInfoTransfers
            where (transfer.userInfo["command"] as? String) == FormaWatchSnapshot.command {
                transfer.cancel()
            }
            session.transferUserInfo(snapshot.payload)
        }
        lastSent = snapshot
        lastSentAt = now
    }

    /// Только на `queue`
    private static func scheduleRetry(after delay: TimeInterval) {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + max(1, delay)) {
            retryScheduled = false
            sendLatest()
        }
    }
}
