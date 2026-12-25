// Modified by Michael Tyson for Outpost.
// FILE: SidebarBottomActionBar.swift
// Purpose: Shows Search Chats and hides New Chat while search is active.
// Layer: View Component
// Exports: SidebarBottomActionBar
// Depends on: SwiftUI, SidebarActionPill, SidebarSearchField, AdaptiveGlassModifier

import SwiftUI

struct SidebarBottomActionBar: View {
    @Binding var searchText: String
    @Binding var isSearchActive: Bool
    let isChatEnabled: Bool
    let isCreatingThread: Bool
    let onTapChat: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            SidebarSearchField(text: $searchText, isActive: $isSearchActive)

            if !isSearchEngaged {
                chatButton
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isSearchEngaged)
        .padding(.horizontal, 16)
        // safeAreaBar(edge:.bottom) on iOS 26 already adds the system safe-area
        // inset, so we only need a tiny visual gap above/below the controls.
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    // Keeps the row uncramped while a filter is live: the search field's own
    // dismiss button already occupies the trailing slot in that state.
    private var isSearchEngaged: Bool {
        isSearchActive || !searchText.isEmpty
    }

    private var chatButton: SidebarActionPill {
        SidebarActionPill(
            iconSystemName: "square.and.pencil",
            style: .accent,
            isEnabled: isChatEnabled,
            isLoading: isCreatingThread,
            accessibilityLabel: "New chat",
            onTap: onTapChat
        )
    }
}

#if DEBUG
#Preview {
    @Previewable @State var searchText = ""
    @Previewable @State var isSearchActive = false

    SidebarBottomActionBar(
        searchText: $searchText,
        isSearchActive: $isSearchActive,
        isChatEnabled: true,
        isCreatingThread: false,
        onTapChat: {}
    )
    .environment(CodexService())
}
#endif
