import SwiftUI
import WidgetKit

// Виджеты циферблата Apple Watch. Расширение отдельное от виджетов телефона (`Widgets/`): компликации
// собираются под watchOS, у них свои размеры и один общий снимок данных (`FormaWatchSnapshot`).

@main
struct FormaWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        FormaWatchStepsWidget()
        FormaWatchWaterWidget()
        FormaWatchTodayWidget()
        FormaWatchRingsWidget()
    }
}
