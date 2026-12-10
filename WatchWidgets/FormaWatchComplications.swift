import SwiftUI
import WidgetKit

// MARK: - Данные

struct FormaWatchEntry: TimelineEntry {
    let date: Date
    let snapshot: FormaWatchSnapshot
}

/// Один источник для всех виджетов: снимок из общего контейнера, пересчитанный на сегодня
struct FormaWatchProvider: TimelineProvider {
    func placeholder(in context: Context) -> FormaWatchEntry {
        FormaWatchEntry(date: Date(), snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (FormaWatchEntry) -> Void) {
        completion(entry(isPreview: context.isPreview))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FormaWatchEntry>) -> Void) {
        // Приложение часов просит перерисовать виджеты, когда приходят новые данные; на случай,
        // если не пришло ничего, перерисовка раз в 15 минут (она же сбрасывает счётчики после полуночи)
        let next = Date().addingTimeInterval(15 * 60)
        completion(Timeline(entries: [entry(isPreview: false)], policy: .after(next)))
    }

    private func entry(isPreview: Bool) -> FormaWatchEntry {
        if isPreview {
            return FormaWatchEntry(date: Date(), snapshot: .sample)
        }
        let stored = FormaWatchSnapshot.load() ?? .empty
        return FormaWatchEntry(date: Date(), snapshot: stored.forToday())
    }
}

// MARK: - Цвета и подписи

enum FormaWatchStyle {
    /// Цвета колец как в приложении: шаги, вода, активная энергия
    static let steps = Color(red: 1.0, green: 45 / 255, blue: 85 / 255)
    static let water = Color(red: 0, green: 191 / 255, blue: 1.0)
    static let energy = Color(red: 50 / 255, green: 215 / 255, blue: 75 / 255)

    /// 6840 → «6,8К», 9999 → «10К», 12500 → «13К»: в круглый виджет помещаются четыре знака
    static func compact(_ value: Int) -> String {
        if value < 1_000 { return "\(value)" }
        let thousands = Double(value) / 1_000
        if thousands >= 9.95 { return "\(Int(thousands.rounded()))К" }
        let tenths = (thousands * 10).rounded() / 10
        if tenths.truncatingRemainder(dividingBy: 1) == 0 { return "\(Int(tenths))К" }
        return String(format: "%.1f", tenths).replacingOccurrences(of: ".", with: ",") + "К"
    }

    /// 1750 → «1,8»: число литров для круглого виджета, где единицу заменяет значок капли
    static func litersNumber(_ ml: Double) -> String {
        String(format: "%.1f", max(0, ml) / 1_000).replacingOccurrences(of: ".", with: ",")
    }

    /// 8,66 → «8,7 км»: дистанция за день с одним знаком после запятой
    static func kilometers(_ km: Double) -> String {
        String(format: "%.1f", max(0, km)).replacingOccurrences(of: ".", with: ",") + " км"
    }

    /// 1750 → «1,75 л» для воды в строке; мелкие значения остаются в миллилитрах
    static func liters(_ ml: Double) -> String {
        if ml < 1_000 { return "\(Int(ml.rounded())) мл" }
        let text = String(format: "%.2f", ml / 1_000).replacingOccurrences(of: ".", with: ",")
        let trimmed = text.hasSuffix("0") ? String(text.dropLast()) : text
        return "\(trimmed) л"
    }
}

/// Прямоугольный виджет «одно крупное число»: строка с целью сверху и значение на всю ширину под ней.
/// Шрифт крупный с запасом и сжимается сам, если число длинное или место на циферблате меньше.
struct FormaWatchBigNumber: View {
    let icon: String
    let caption: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .font(.system(.footnote, design: .rounded, weight: .semibold))
            .foregroundStyle(tint)
            .widgetAccentable()

            Text(value)
                .font(.system(size: 46, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - Шаги

struct FormaWatchStepsWidget: Widget {
    let kind = "FormaWatchSteps"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FormaWatchProvider()) { entry in
            FormaWatchStepsView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Шаги")
        .description("Шаги за сегодня и путь к цели.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    }
}

struct FormaWatchStepsView: View {
    let snapshot: FormaWatchSnapshot
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            Gauge(value: snapshot.stepsProgress) {
                Image(systemName: "figure.walk")
            } currentValueLabel: {
                Text(FormaWatchStyle.compact(snapshot.steps))
            }
            .gaugeStyle(.accessoryCircular)
            .tint(FormaWatchStyle.steps)
        case .accessoryRectangular:
            // Как у часов-шагомеров: маленькая строка с километрами сверху, под ней число шагов на всю ширину.
            // Пока телефон не прислал дистанцию (старая версия), сверху цель
            FormaWatchBigNumber(
                icon: "figure.walk",
                caption: snapshot.distanceKm.map(FormaWatchStyle.kilometers) ?? "из \(snapshot.stepGoal.formatted())",
                value: snapshot.steps.formatted(),
                tint: FormaWatchStyle.steps
            )
        case .accessoryInline:
            Label("\(snapshot.steps.formatted()) шагов", systemImage: "figure.walk")
        case .accessoryCorner:
            Image(systemName: "figure.walk")
                .font(.title3)
                .widgetAccentable()
                .widgetLabel {
                    ProgressView(value: snapshot.stepsProgress)
                        .tint(FormaWatchStyle.steps)
                }
        default:
            Text(FormaWatchStyle.compact(snapshot.steps))
        }
    }
}

// MARK: - Вода

struct FormaWatchWaterWidget: Widget {
    let kind = "FormaWatchWater"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FormaWatchProvider()) { entry in
            FormaWatchWaterView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Вода")
        .description("Выпитая вода за сегодня и путь к норме.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    }
}

struct FormaWatchWaterView: View {
    let snapshot: FormaWatchSnapshot
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            Gauge(value: snapshot.waterProgress) {
                Image(systemName: "drop.fill")
            } currentValueLabel: {
                Text(FormaWatchStyle.litersNumber(snapshot.waterMl))
            }
            .gaugeStyle(.accessoryCircular)
            .tint(FormaWatchStyle.water)
        case .accessoryRectangular:
            FormaWatchBigNumber(
                icon: "drop.fill",
                caption: "из \(FormaWatchStyle.liters(snapshot.waterGoalMl))",
                value: FormaWatchStyle.liters(snapshot.waterMl),
                tint: FormaWatchStyle.water
            )
        case .accessoryInline:
            Label(FormaWatchStyle.liters(snapshot.waterMl), systemImage: "drop.fill")
        case .accessoryCorner:
            Image(systemName: "drop.fill")
                .font(.title3)
                .widgetAccentable()
                .widgetLabel {
                    ProgressView(value: snapshot.waterProgress)
                        .tint(FormaWatchStyle.water)
                }
        default:
            Text(FormaWatchStyle.liters(snapshot.waterMl))
        }
    }
}

// MARK: - Сегодня: шаги, вода и энергия вместе

struct FormaWatchTodayWidget: Widget {
    let kind = "FormaWatchToday"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FormaWatchProvider()) { entry in
            FormaWatchTodayView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Сегодня")
        .description("Шаги, вода и активная энергия одним взглядом.")
        .supportedFamilies([.accessoryRectangular, .accessoryInline])
    }
}

struct FormaWatchTodayView: View {
    let snapshot: FormaWatchSnapshot
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 3) {
                row(icon: "figure.walk", tint: FormaWatchStyle.steps, text: "\(snapshot.steps.formatted()) шагов", progress: snapshot.stepsProgress)
                row(icon: "drop.fill", tint: FormaWatchStyle.water, text: FormaWatchStyle.liters(snapshot.waterMl), progress: snapshot.waterProgress)
                row(icon: "flame.fill", tint: FormaWatchStyle.energy, text: "\(Int(snapshot.activeCalories.rounded())) ккал", progress: snapshot.caloriesProgress)
            }
        default:
            Text("\(snapshot.steps.formatted()) шагов · \(FormaWatchStyle.liters(snapshot.waterMl))")
        }
    }

    /// Строка с маленьким значком цвета показателя и процентом цели справа
    private func row(icon: String, tint: Color, text: String, progress: Double) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(tint)
                .frame(width: 14)
            Text(text)
                .font(.footnote)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Text("\(Int((progress * 100).rounded()))%")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}
