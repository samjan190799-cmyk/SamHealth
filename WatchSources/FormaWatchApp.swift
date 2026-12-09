import SwiftUI

@main
struct FormaWatchApp: App {
    init() {
        // Сессия связи с телефоном нужна с первой секунды, в том числе при фоновом запуске ради данных компликаций
        _ = WatchConnectivityManager.shared
    }

    @SceneBuilder var body: some Scene {
        WindowGroup {
            NavigationStack {
                WorkoutWatchView()
            }
        }
    }
}
