import WidgetKit
import SwiftUI
import KnifeKit

// Home / Lock Screen widget: which tabs are working or waiting for you, and the usage limits.
// It shows the snapshot the app last wrote to the app group (MirrorStore, after each sync) and
// is reloaded by the app — in the background that happens on the Mac's silent pushes, which
// iOS throttles, so the time in the corner says how old the picture is.

struct Entry: TimelineEntry {
    let date: Date
    let snap: WidgetSnapshot?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: .now, snap: .sample) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now, snap: context.isPreview ? .sample : WidgetSnapshot.load()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        // nothing here changes by itself: the app reloads the timeline when the snapshot does
        completion(Timeline(entries: [Entry(date: .now, snap: WidgetSnapshot.load())], policy: .never))
    }
}

struct WidgetBody: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    let snap: WidgetSnapshot?

    private var home: Bool { family == .systemSmall || family == .systemMedium }

    var body: some View {
        Group {
            if let snap {
                switch family {
                case .systemMedium: MediumFace(snap: snap)
                case .accessoryRectangular: RectFace(snap: snap)
                case .accessoryCircular: ZStack { AccessoryWidgetBackground(); CircleFace(snap: snap) }
                case .accessoryInline: Text("knife · " + snap.summary)
                default: SmallFace(snap: snap)
                }
            } else {
                Text("open Knife to sync").font(wmono(10))
            }
        }
        .foregroundStyle(Color.primary)
        .environment(\.colorScheme, home ? .light : scheme) // ink on paper on the Home Screen
        .containerBackground(for: .widget) { Color.white }
        // a tap opens the tab that is waiting for you, else just the app
        .widgetURL((snap?.tabs.first { $0.attention }?.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
            .flatMap { URL(string: "knife://tab/" + $0) })
    }
}

@main
struct KnifeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "KnifeSessions", provider: Provider()) { WidgetBody(snap: $0.snap) }
            .configurationDisplayName("Knife sessions")
            .description("Which tabs are working or waiting for you, and your usage limits.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}
