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
    private static var lastSent: FormaWatchSnapshot?
    private static var lastSentAt: Date = .distantPast
    private static var lastQueuedAt: Date = .distantPast

    /// Подключает отправку к сохранению снимка виджетов. Вызывается при каждом запуске процесса,
    /// в том числе фоновом: тогда данные уходят на часы и без открытого приложения.
    static func install() {
        FormaWidgetDataManager.shared.onSnapshotSaved = { snapshot in
            push(FormaWatchSnapshot(widget: snapshot))
        }
    }

    /// Передаёт снимок часам, если часы есть, приложение на них стоит и данные заметно изменились
    static func push(_ snapshot: FormaWatchSnapshot) {
        queue.async {
            guard WCSession.isSupported() else { return }
            let session = WCSession.default
            guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }

            let now = Date()
            // Не чаще раза в минуту и только при заметном изменении
            guard now.timeIntervalSince(lastSentAt) >= 60 else { return }
            if let previous = lastSent, !snapshot.differsEnoughToSend(from: previous) { return }

            if session.isComplicationEnabled, session.remainingComplicationUserInfoTransfers > 0 {
                // Особая очередь для компликаций: будит приложение часов сразу, но передач ограниченное число в сутки
                session.transferCurrentComplicationUserInfo(snapshot.payload)
            } else if now.timeIntervalSince(lastQueuedAt) >= 15 * 60 {
                // Компликации на циферблате нет или лимит исчерпан: кладём свежие данные в обычную очередь,
                // прежние неотправленные снимки отменяем, чтобы очередь не росла
                for transfer in session.outstandingUserInfoTransfers
                where (transfer.userInfo["command"] as? String) == FormaWatchSnapshot.command {
                    transfer.cancel()
                }
                session.transferUserInfo(snapshot.payload)
                lastQueuedAt = now
            } else {
                return
            }
            lastSent = snapshot
            lastSentAt = now
        }
    }
}
