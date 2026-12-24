@main
enum PanelLayoutChecks {
    static func main() {
        var layout = TerminalPanelLayout()
        func space(_ focus: TerminalPanelLayout.Focus? = nil, wide: Bool = false,
                   height: Double = 800) -> TerminalPanelLayout.Space {
            .init(height: height, wide: wide, compact: 90, minimumChat: 170,
                  minimumTerminal: 180, keyboardFocus: focus)
        }
        layout.toggle()
        precondition(layout.height(in: space()) == 320)
        layout.settle(in: space(), translation: -80, projected: -95)
        precondition(layout.height(in: space(.terminal)) == 630)
        precondition(layout.height(in: space(.conversation)) == 90)
        precondition(layout.height(in: space(wide: true)) == 320)
        precondition(layout.height(in: space()) == 400)
        precondition(layout.height(in: space(.terminal, height: 245)) == 245)
        precondition(layout.height(in: space(.conversation, height: 245)) == 75)
        layout.settle(in: space(), translation: 310, projected: 310)
        precondition(layout.state == .compact)
        layout.settle(in: space(height: 200), translation: 0, projected: 0)
        precondition(layout.state == .compact)
        layout.settle(in: space(), translation: 10, projected: 180)
        precondition(layout.state == .hidden)
        layout.toggle()
        precondition(layout.state == .compact)
        layout.settle(in: space(), translation: -100, projected: -700)
        precondition(layout.state == .expanded)
        layout.show(.split)
        precondition(layout.height(in: space()) == 400)
        let tiny = space(.terminal, height: 75)
        precondition(layout.visibleState(in: tiny) == .expanded)
        layout.restore(in: tiny)
        precondition(layout.visibleState(in: tiny) == .hidden)
        print("Panel snapping, focus restoration and independent size classes passed")
    }
}
