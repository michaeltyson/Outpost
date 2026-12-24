import SwiftUI

/// Keeps the conversation and terminal mounted while resizing either pane.
/// The caller owns focus and routes input only to the visible responder.
struct TerminalWorkspacePanel<Conversation: View, Terminal: View>: View {
    @Binding var layout: TerminalPanelLayout
    let keyboardFocus: TerminalPanelLayout.Focus?
    let conversation: Conversation
    var composerReveal = 0
    // Restore reveals the conversation even if the window cannot fit both panes.
    @ViewBuilder let terminal: (_ state: TerminalPanelLayout.State, _ restore: @escaping () -> Void) -> Terminal

    @Environment(\.displayScale) private var displayScale
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var manualSize = false
    @GestureState private var drag: CGFloat = 0
    @ScaledMetric private var compactHeight = 108.0
    @ScaledMetric private var minimumChat = 168.0
    @ScaledMetric private var minimumTerminal = 184.0

    var body: some View {
        GeometryReader { proxy in
            let space = TerminalPanelLayout.Space(
                height: proxy.size.height, wide: sizeClass == .regular,
                compact: compactHeight, minimumChat: minimumChat,
                minimumTerminal: minimumTerminal, keyboardFocus: manualSize ? nil : keyboardFocus
            )
            let settled = layout.height(in: space)
            let height = min(space.height, max(0, settled - drag))
            let chatHeight = max(0, space.height - height)
            VStack(spacing: 0) {
                conversation
                    .frame(height: chatHeight)
                    .clipped()
                    .allowsHitTesting(chatHeight > 0)
                    .accessibilityHidden(chatHeight == 0)
                terminal(layout.visibleState(in: space)) { restore(in: space) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(height: height, alignment: .top)
                    .clipped()
                    .background {
                        // Extend only the panel finish under the home indicator.
                        // Keep the PTY grid and its touch coordinates in the safe area.
                        if height > 0 {
                            Color(uiColor: TerminalLiveSurface.paper)
                                .ignoresSafeArea(.container, edges: .bottom)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if height > 0 {
                            Color.white.opacity(0.16)
                                .frame(width: 1 / displayScale)
                                .ignoresSafeArea(.container, edges: .bottom)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .top) {
                        // Keep the gesture mounted until the drag settles, even at zero height.
                        if layout.state != .expanded && settled > 0 {
                            Color.white.opacity(0.16)
                                .frame(height: 1 / displayScale)
                                .allowsHitTesting(false)
                                .overlay(alignment: .top) { divider(space).offset(y: -8) }
                        }
                    }
                    .allowsHitTesting(settled > 0)
                    .accessibilityHidden(height == 0)
            }
        }
        .onChange(of: keyboardFocus) { manualSize = false }
        .onChange(of: layout) { manualSize = keyboardFocus != nil }
        .onChange(of: composerReveal) { manualSize = false }
    }

    private func restore(in space: TerminalPanelLayout.Space) {
        manualSize = keyboardFocus != nil
        layout.restore(in: space)
    }

    private func divider(_ space: TerminalPanelLayout.Space) -> some View {
        Capsule()
            .fill(Color.white.opacity(0.32))
            .frame(width: 30, height: 3)
            .padding(.top, 14)
            .frame(width: 80, height: 20, alignment: .top)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($drag) { value, offset, _ in offset = value.translation.height }
                .onEnded { value in
                    manualSize = keyboardFocus != nil
                    layout.settle(in: space, translation: value.translation.height,
                                  projected: value.predictedEndTranslation.height)
                })
            .accessibilityLabel("Terminal divider")
            .accessibilityAction(named: "Expand terminal") { layout.show(.expanded) }
            .accessibilityAction(named: "Show conversation") {
                if space.fitsSplit { restore(in: space) } else { layout.show(.hidden) }
            }
            .accessibilityAction(named: "Minimize terminal") { layout.show(.compact) }
            .accessibilityAction(named: "Hide terminal") { layout.show(.hidden) }
    }
}

#if DEBUG
// Exercise real keyboard transitions and independently scrolling panes in Canvas.
#Preview("Terminal workspace") {
    @Previewable @State var layout = TerminalPanelLayout()
    @Previewable @State var draft = ""
    @Previewable @State var input = ""
    @Previewable @FocusState var focus: TerminalPanelLayout.Focus?

    VStack(spacing: 0) {
        Button("Toggle Terminal") {
            focus = nil
            layout.toggle()
        }
        TerminalWorkspacePanel(layout: $layout, keyboardFocus: focus, conversation: VStack {
            List(0..<60, id: \.self) { index in Text("Message \(index)") }
            TextField("Ask a follow-up", text: $draft)
                .focused($focus, equals: .conversation)
                .padding()
        }) { state, restore in
            VStack {
                if state == .compact {
                    Button("Show shell") { focus = nil; restore() }
                } else {
                    Button(state == .expanded ? "Show conversation" : "Expand") {
                        focus = nil
                        if state == .expanded { restore() }
                        else { layout.show(.expanded) }
                    }
                    ScrollView {
                        Text((0..<500).map { "Output line \($0)" }.joined(separator: "\n"))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    TextField("Shell input", text: $input)
                        .focused($focus, equals: .terminal)
                }
            }
            .font(.system(.body, design: .monospaced))
            .padding(.horizontal)
        }
    }
}
#endif
