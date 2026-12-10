import SwiftUI
import WidgetKit

// MARK: - Кольца дня на циферблате
//
// Фирменный вид Forma: три кольца, как на героях приложения. Снаружи шаги, в середине вода,
// внутри активная энергия. Цвета те же, что у остальных виджетов часов (`FormaWatchStyle`).

struct FormaWatchRingsWidget: Widget {
    let kind = "FormaWatchRings"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FormaWatchProvider()) { entry in
            FormaWatchRingsView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Кольца")
        .description("Шаги, вода и активная энергия тремя кольцами.")
        .supportedFamilies([.accessoryCircular])
    }
}

struct FormaWatchRingsView: View {
    let snapshot: FormaWatchSnapshot

    var body: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            // Толщина кольца и зазор от размера слота: на 41 и 49 мм кольца выглядят одинаково
            let line = size * 0.12
            let step = line + size * 0.03
            ZStack {
                FormaWatchRing(progress: snapshot.stepsProgress, tint: FormaWatchStyle.steps, line: line)
                FormaWatchRing(progress: snapshot.waterProgress, tint: FormaWatchStyle.water, line: line)
                    .padding(step)
                FormaWatchRing(progress: snapshot.caloriesProgress, tint: FormaWatchStyle.energy, line: line)
                    .padding(step * 2)
            }
            .frame(width: size, height: size)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(2)
    }
}

/// Одно кольцо: бледная дорожка и дуга прогресса от верхней точки по часовой стрелке
struct FormaWatchRing: View {
    let progress: Double
    let tint: Color
    let line: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.25), lineWidth: line)
            if progress > 0 {
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .widgetAccentable()
            }
        }
        // Обводка рисуется по обе стороны контура: отступ в половину толщины держит кольцо внутри слота
        .padding(line / 2)
    }
}
