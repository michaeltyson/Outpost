// Modified by Michael Tyson for Outpost.
import SwiftUI

// Keep the icon and title aligned with the parent conversation rows, including during loading.
struct SidebarProjectShowMoreButton: View {
    let title: String
    var loading = false
    var failed = false
    let reveal: () -> Void

    var body: some View {
        HapticButton(action: reveal) {
            HStack(spacing: 6) {
                Group {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: failed ? "arrow.clockwise" : "ellipsis")
                            .font(AppFont.system(size: 15, weight: .semibold))
                    }
                }
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
                Text(loading ? "Loading…" : failed ? "Couldn’t load chats. Retry" : title)
                    .font(AppFont.subheadline(weight: .medium))
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .padding(.horizontal, 6)
    }
}
