import SwiftUI
import WidgetKit

struct QuickCaptureWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DaneTasks.capture", provider: CaptureProvider()) { _ in
            CaptureFace()
                .containerBackground(.background, for: .widget)
                .widgetURL(URL(string: "danetasks://capture"))
        }
        .configurationDisplayName("Quick Capture")
        .description("Open a blank task with the keyboard ready.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private struct CaptureEntry: TimelineEntry { let date: Date }

private struct CaptureProvider: TimelineProvider {
    func placeholder(in context: Context) -> CaptureEntry { CaptureEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (CaptureEntry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<CaptureEntry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

private struct CaptureFace: View {
    @Environment(\.widgetFamily) private var family

    @ViewBuilder var body: some View {
        switch family {
        case .accessoryInline:
            Label("Add task", systemImage: "plus.circle.fill")
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "plus").font(.title2.bold()).widgetAccentable()
            }
            .accessibilityLabel("Add a task")
        case .accessoryRectangular:
            Label("Add a task", systemImage: "plus.circle.fill").font(.headline)
        default:
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: "plus.circle.fill")
                    .font(.largeTitle).foregroundStyle(.blue).widgetAccentable()
                Spacer(minLength: 2)
                Text("Quick Capture").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text("Add a task").font(.title3.bold())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}
