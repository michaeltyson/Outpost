// Modified by Michael Tyson for Outpost.
// FILE: UsageStatusSummaryContent.swift
// Purpose: Shared usage + rate-limit summary used by status, settings, and context popovers.
// Layer: View Component
// Exports: UsageStatusSummaryContent, UsageStatusRefreshControl
// Depends on: SwiftUI, ContextWindowUsage, CodexRateLimitStatus

import SwiftUI

struct UsageStatusRefreshControl {
    let title: String
    let isRefreshing: Bool
    let action: () -> Void
}

struct UsageStatusSummaryContent: View {
    enum ContextPlacement {
        case top
        case bottom
    }

    let contextWindowUsage: ContextWindowUsage?
    let showsContextWindowSection: Bool
    let rateLimitBuckets: [CodexRateLimitBucket]
    let resetCredits: CodexResetCredits?
    let isLoadingRateLimits: Bool
    let rateLimitsErrorMessage: String?
    let contextPlacement: ContextPlacement
    let refreshControl: UsageStatusRefreshControl?

    init(
        contextWindowUsage: ContextWindowUsage?,
        showsContextWindowSection: Bool = true,
        rateLimitBuckets: [CodexRateLimitBucket],
        resetCredits: CodexResetCredits?,
        isLoadingRateLimits: Bool,
        rateLimitsErrorMessage: String?,
        contextPlacement: ContextPlacement = .top,
        refreshControl: UsageStatusRefreshControl? = nil
    ) {
        self.contextWindowUsage = contextWindowUsage
        self.showsContextWindowSection = showsContextWindowSection
        self.rateLimitBuckets = rateLimitBuckets
        self.resetCredits = resetCredits
        self.isLoadingRateLimits = isLoadingRateLimits
        self.rateLimitsErrorMessage = rateLimitsErrorMessage
        self.contextPlacement = contextPlacement
        self.refreshControl = refreshControl
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsContextWindowSection && contextPlacement == .top {
                contextSection
            }

            if showsDividerBeforeRateLimits {
                Divider()
            }

            rateLimitsSection

            if showsContextWindowSection && contextPlacement == .bottom {
                Divider()
                contextSection
            }
        }
    }

    // ─── Shared Sections ────────────────────────────────────────

    private var showsDividerBeforeRateLimits: Bool {
        guard showsContextWindowSection, contextPlacement == .top else { return false }
        return resetCredits != nil || !rateLimitRows.isEmpty || isLoadingRateLimits || !(rateLimitsErrorMessage?.isEmpty ?? true)
    }

    private var rateLimitsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Rate limits")
                    .font(AppFont.subheadline(weight: .semibold))

                Spacer(minLength: 12)

                if isLoadingRateLimits && refreshControl?.isRefreshing != true {
                    ProgressView()
                        .controlSize(.small)
                }

                if let refreshControl {
                    refreshButton(refreshControl)
                }
            }

            if !rateLimitRows.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(rateLimitRows) { row in
                        rateLimitRow(row)
                    }
                }
            } else if resetCredits == nil {
                if let rateLimitsErrorMessage, !rateLimitsErrorMessage.isEmpty {
                    Text(rateLimitsErrorMessage)
                        .font(AppFont.caption())
                        .foregroundStyle(.secondary)
                } else if isLoadingRateLimits {
                    Text("Loading current limits...")
                        .font(AppFont.caption())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Rate limits are unavailable for this account.")
                        .font(AppFont.caption())
                        .foregroundStyle(.secondary)
                }
            }

            ResetCreditSection(summary: resetCredits)
        }
    }

    private var contextSection: some View {
        let displayUsage = contextWindowUsage ?? .zero

        return VStack(alignment: .leading, spacing: 12) {
            Text("Context window")
                .font(AppFont.subheadline(weight: .semibold))

            metricRow(
                label: "Context",
                value: contextValue(for: displayUsage),
                detail: contextDetail(for: displayUsage),
                monospace: true
            )

            progressBar(progress: displayUsage.fractionUsed)
        }
    }

    // ─── Row Rendering ──────────────────────────────────────────

    private var rateLimitRows: [CodexRateLimitDisplayRow] {
        CodexRateLimitBucket.visibleDisplayRows(from: rateLimitBuckets)
    }

    private func refreshButton(_ refreshControl: UsageStatusRefreshControl) -> some View {
        Button(action: refreshControl.action) {
            HStack(spacing: 4) {
                if refreshControl.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    OutpostIcon.image(systemName: "arrow.clockwise")
                        .font(AppFont.system(size: 11, weight: .medium))
                }

                Text(refreshControl.isRefreshing ? "Refreshing..." : refreshControl.title)
                    .font(AppFont.subheadline())
            }
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(refreshControl.isRefreshing)
    }

    private func rateLimitRow(_ row: CodexRateLimitDisplayRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(row.label)
                    .font(AppFont.mono(.callout))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 12)

                Text("\(row.window.remainingPercent)% left")
                    .font(AppFont.mono(.callout))
                    .foregroundStyle(.primary)

                if let resetText = resetLabel(for: row.window) {
                    Text("(\(resetText))")
                        .font(AppFont.mono(.caption))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                progressBar(progress: Double(row.window.remainingPercent) / 100)

                if let reset = row.window.resetsAt,
                   let minutes = row.window.windowDurationMins, minutes > 0 {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let fraction = reset.timeIntervalSince(context.date) / (Double(minutes) * 60)
                        progressBar(progress: fraction, height: 5, color: .secondary)
                            .accessibilityElement()
                            .accessibilityLabel("Time until reset")
                            .accessibilityValue(min(max(fraction, 0), 1).formatted(.percent.precision(.fractionLength(0))))
                    }
                }
            }
        }
    }

    private func metricRow(
        label: String,
        value: String,
        detail: String? = nil,
        monospace: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(label):")
                .font(AppFont.mono(.callout))
                .foregroundStyle(.secondary)

            Spacer(minLength: 12)

            Text(value)
                .font(monospace ? AppFont.mono(.callout) : AppFont.headline(weight: .semibold))
                .foregroundStyle(.primary)

            if let detail {
                Text(detail)
                    .font(AppFont.mono(.caption))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }

    private func progressBar(progress: Double, height: CGFloat = 14, color: Color = .primary) -> some View {
        let clampedProgress = min(max(progress, 0), 1)

        return GeometryReader { geometry in
            let totalWidth = max(geometry.size.width, 1)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.1))

                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(color)
                    .frame(width: totalWidth * CGFloat(clampedProgress))
            }
        }
        .frame(height: height)
    }

    // ─── Formatting Helpers ─────────────────────────────────────

    private func compactTokenCount(_ count: Int) -> String {
        switch count {
        case 1_000_000...:
            let value = Double(count) / 1_000_000
            return value.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(value))M"
                : String(format: "%.1fM", value)
        case 1_000...:
            let value = Double(count) / 1_000
            return value.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(value))K"
                : String(format: "%.1fK", value)
        default:
            return groupedTokenCount(count)
        }
    }

    private func contextValue(for usage: ContextWindowUsage) -> String {
        usage.tokenLimit > 0 ? "\(usage.percentRemaining)% left" : "0 used"
    }

    private func contextDetail(for usage: ContextWindowUsage) -> String? {
        guard usage.tokenLimit > 0 else { return nil }
        return "(\(compactTokenCount(usage.tokensUsed)) used / \(compactTokenCount(usage.tokenLimit)))"
    }

    private func groupedTokenCount(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    private func resetLabel(for window: CodexRateLimitWindow) -> String? {
        guard let resetsAt = window.resetsAt else { return nil }

        let calendar = Calendar.current
        let now = Date()

        if calendar.isDate(resetsAt, inSameDayAs: now) {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            return "resets \(formatter.string(from: resetsAt))"
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM HH:mm"
        return "resets \(formatter.string(from: resetsAt))"
    }
}

private struct ResetCreditSection: View {
    let summary: CodexResetCredits?
    @Environment(CodexService.self) private var codex
    @State private var selection: CodexResetCredits.Credit?
    @State private var confirming = false
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let summary {
                HStack {
                    LabeledContent("Available resets", value: String(summary.availableCount))
                        .font(AppFont.subheadline(weight: .semibold))
                    if codex.isUsingReset {
                        ProgressView().controlSize(.small)
                    }
                }
                ForEach(summary.credits) { credit in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(credit.title)
                            if let expiry = credit.expiresAt {
                                Text("Expires \(expiry.formatted(date: .abbreviated, time: .shortened))")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(AppFont.caption())
                        Spacer()
                        useButton(for: credit)
                    }
                }
                if summary.availableCount > 0 && summary.credits.isEmpty {
                    useButton(for: nil)
                }
            }
            if let result {
                Text(result).font(AppFont.caption()).foregroundStyle(.secondary)
            }
        }
        .alert("Use one Codex reset?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Use reset") {
                result = nil
                Task { [selection] in
                    result = await codex.useRateLimitReset(selection)
                }
            }
        } message: {
            if let selection {
                Text("This will spend “\(selection.title)” to reset eligible limits for your account.")
            } else {
                Text("Codex will spend the next available reset to reset eligible limits for your account.")
            }
        }
    }

    private func useButton(for credit: CodexResetCredits.Credit?) -> some View {
        Button("Use reset") {
            selection = credit
            confirming = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!codex.isConnected || codex.isUsingReset || codex.isLoadingRateLimits)
    }
}
