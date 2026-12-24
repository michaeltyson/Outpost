// Modified by Michael Tyson for Outpost.
// FILE: OutpostLockScreenWidget.swift
// Purpose: Lock Screen / Always-On accessory widget that surfaces the Outpost
//          filled logo. Tapping the widget launches Outpost on the host
//          device. Three accessory families are supported so the user can pick
//          the layout that fits their Lock Screen.
// Layer: Widget Extension

import SwiftUI
import WidgetKit
import ActivityKit

struct OutpostLockScreenEntry: TimelineEntry {
    let date: Date
}

struct OutpostLockScreenProvider: TimelineProvider {
    func placeholder(in context: Context) -> OutpostLockScreenEntry {
        OutpostLockScreenEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (OutpostLockScreenEntry) -> Void) {
        completion(OutpostLockScreenEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<OutpostLockScreenEntry>) -> Void) {
        // Static branding widget — no time-based refresh required.
        let timeline = Timeline(entries: [OutpostLockScreenEntry(date: Date())], policy: .never)
        completion(timeline)
    }
}

struct OutpostLockScreenWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: OutpostLockScreenEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                circularBody
            case .accessoryRectangular:
                rectangularBody
            case .accessoryInline:
                inlineBody
            default:
                EmptyView()
            }
        }
        .containerBackground(.clear, for: .widget)
    }

    private var circularBody: some View {
        // Keep the circular accessory as a bare glyph; the Lock Screen slot
        // already supplies the surrounding widget chrome.
        Image("AppLogo")
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .widgetAccentable()
    }

    private var rectangularBody: some View {
        HStack(spacing: 8) {
            Image("AppLogo")
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: 28, height: 28)
                .widgetAccentable()

            VStack(alignment: .leading, spacing: 0) {
                Text("Outpost")
                    .font(.headline)
                    .lineLimit(1)
                Text("Open Codex chat")
                    .font(.caption)
                    .opacity(0.8)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var inlineBody: some View {
        // Inline accessories collapse to a single line next to the clock; the
        // image is auto-tinted by the system.
        Label("Outpost", image: "AppLogo")
    }
}

struct OutpostLockScreenWidget: Widget {
    static let kind = "org.outpost.local.widget.LockScreen"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: OutpostLockScreenProvider()) { entry in
            OutpostLockScreenWidgetView(entry: entry)
        }
        .configurationDisplayName("Outpost")
        .description("Quick access to Outpost from your Lock Screen.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct OutpostDisplayIslandLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: OutpostDisplayIslandAttributes.self) { context in
            OutpostDisplayIslandLockScreenView(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Color(red: 0.05, green: 0.055, blue: 0.06))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(context.state.primaryThreadURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    OutpostDisplayIslandCountView(
                        value: context.state.runningConversations.count,
                        title: context.isStale ? "Paused" : "Running",
                        tint: runningCountTint(for: context.state, isStale: context.isStale)
                    )
                    .padding(.leading, 8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    OutpostDisplayIslandCountView(
                        value: reviewCount(for: context.state),
                        title: "Review",
                        tint: reviewCountTint(for: context.state)
                    )
                    .padding(.trailing, 8)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        OutpostDisplayIslandExpandedList(state: context.state, isStale: context.isStale, style: .island)

                        // When the app can no longer push updates the counts/timers
                        // freeze; surface how old the data is instead of hiding it,
                        // so a "Paused" island still tells the truth.
                        if context.isStale {
                            Label {
                                Text(context.state.updatedAt, style: .relative)
                            } icon: {
                                Image(systemName: "clock")
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 2)
                }
            } compactLeading: {
                OutpostDisplayIslandMark()
                    .padding(.vertical, 2)
            } compactTrailing: {
                Text(compactStatusText(for: context.state))
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
            } minimal: {
                OutpostDisplayIslandMark()
                    .padding(.vertical, 2)
            }
            .keylineTint(context.isStale ? .gray : .green)
            .widgetURL(context.state.primaryThreadURL)
        }
    }

    private func runningCountTint(for state: OutpostDisplayIslandAttributes.ContentState, isStale: Bool) -> Color {
        // Only assert live-green when there is something actually running; a stale
        // or zero count is neutral so it doesn't read as active progress.
        if isStale || state.runningConversations.isEmpty {
            return .secondary
        }
        return .green
    }

    private func reviewCount(for state: OutpostDisplayIslandAttributes.ContentState) -> Int {
        state.completedConversations.count + state.failedConversations.count
    }

    private func reviewCountTint(for state: OutpostDisplayIslandAttributes.ContentState) -> Color {
        if reviewCount(for: state) == 0 {
            return .secondary
        }
        return state.failedConversations.isEmpty ? .cyan : .orange
    }

    private func compactStatusText(for state: OutpostDisplayIslandAttributes.ContentState) -> String {
        let runningCount = state.runningConversations.count
        if runningCount > 0 {
            return "\(runningCount)"
        }
        if !state.failedConversations.isEmpty {
            return "!"
        }
        return "\(state.completedConversations.count)"
    }
}

private struct OutpostDisplayIslandLockScreenView: View {
    let state: OutpostDisplayIslandAttributes.ContentState
    var isStale: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                OutpostDisplayIslandMark()
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Outpost")
                        .font(.subheadline.weight(.semibold))
                    Text(headerSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }

            OutpostDisplayIslandExpandedList(state: state, isStale: isStale)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var headerSubtitle: String {
        let running = state.runningConversations.count
        let completed = state.completedConversations.count
        let failed = state.failedConversations.count
        // Stale content can no longer vouch for live runs; describe them as paused
        // to match the row rendering.
        let runningLabel = isStale ? "paused" : "running"
        if failed > 0, running > 0 {
            return "\(running) \(runningLabel), \(failed) failed"
        }
        if failed > 0 {
            return failed == 1 ? "1 conversation failed" : "\(failed) conversations failed"
        }
        if running > 0, completed > 0 {
            return "\(running) \(runningLabel), \(completed) ready"
        }
        if running > 0 {
            return running == 1 ? "1 conversation \(runningLabel)" : "\(running) conversations \(runningLabel)"
        }
        return completed == 1 ? "1 conversation ready" : "\(completed) conversations ready"
    }
}

// Distinguishes the Dynamic Island expanded rows (which sit beneath the
// "Running"/"Review" count headers) from the standalone banner rows, so the
// island can drop the per-row status labels the headers already convey while
// the banner keeps them.
private enum OutpostDisplayIslandRowStyle {
    case banner
    case island
}

private struct OutpostDisplayIslandExpandedList: View {
    let state: OutpostDisplayIslandAttributes.ContentState
    var isStale: Bool = false
    var style: OutpostDisplayIslandRowStyle = .banner

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(displayRows) { row in
                if let url = row.threadURL {
                    Link(destination: url) {
                        OutpostDisplayIslandRow(conversation: row, isStale: isStale, style: style)
                    }
                } else {
                    OutpostDisplayIslandRow(conversation: row, isStale: isStale, style: style)
                }
            }
        }
    }

    private var displayRows: [OutpostDisplayIslandConversation] {
        Array((state.runningConversations + state.failedConversations + state.completedConversations).prefix(3))
    }
}

private struct OutpostDisplayIslandRow: View {
    let conversation: OutpostDisplayIslandConversation
    var isStale: Bool = false
    var style: OutpostDisplayIslandRowStyle = .banner

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                Text(conversation.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(conversation.detail.isEmpty ? displayState : conversation.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 1) {
                if !hidesRedundantStatusLabel {
                    Text(displayState)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }

                if let runningStartedAt = conversation.runningStartedAt, !isStaleRunningRow {
                    Text(runningStartedAt, style: .timer)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(hidesRedundantStatusLabel ? tint : .secondary)
                        .lineLimit(1)
                        .multilineTextAlignment(.trailing)
                }
            }
            .frame(width: 62, alignment: .trailing)
        }
    }

    // In the Dynamic Island the leading header already reads "Running", so the
    // per-row "Running" label is pure duplication: drop it for live running rows
    // and let the timer (tinted with the state color) carry the status. The
    // banner keeps the label, and non-running / stale rows keep it too since the
    // header does not disambiguate ready vs failed.
    private var hidesRedundantStatusLabel: Bool {
        style == .island
            && !isStale
            && conversation.resolvedState == .running
            && conversation.runningStartedAt != nil
    }

    // Without updates from the app (suspended/offline) a "Running" row is only a
    // guess; stop the ticking timer and show a neutral state instead of faking
    // live progress.
    private var isStaleRunningRow: Bool {
        isStale && conversation.resolvedState?.isRunningLike == true
    }

    private var displayState: String {
        isStaleRunningRow ? OutpostDisplayIslandConversationState.paused.rawValue : conversation.state
    }

    private var tint: Color {
        if isStaleRunningRow {
            return .secondary
        }
        switch conversation.resolvedState {
        case .ready:
            return .cyan
        case .failed:
            return .orange
        default:
            return .green
        }
    }
}

private struct OutpostDisplayIslandCountView: View {
    let value: Int
    let title: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(value)")
                .font(.headline.weight(.bold))
                .monospacedDigit()
            Text(title)
                .font(.caption2)
                .foregroundStyle(tint)
        }
    }
}

private struct OutpostDisplayIslandMark: View {
    var body: some View {
        Image("AppLogo")
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .foregroundStyle(.white)
    }
}

#if DEBUG
#Preview("Circular", as: .accessoryCircular) {
    OutpostLockScreenWidget()
} timeline: {
    OutpostLockScreenEntry(date: Date())
}

#Preview("Rectangular", as: .accessoryRectangular) {
    OutpostLockScreenWidget()
} timeline: {
    OutpostLockScreenEntry(date: Date())
}

#Preview("Inline", as: .accessoryInline) {
    OutpostLockScreenWidget()
} timeline: {
    OutpostLockScreenEntry(date: Date())
}
#endif
