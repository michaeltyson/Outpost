// Each thread owns its preferred state. Keyboard-driven adjustments are derived
// from geometry and focus, never persisted as the user's last layout.
struct TerminalPanelLayout: Equatable, Codable {
    enum State: String, Codable { case hidden, compact, split, expanded }
    enum Focus { case conversation, terminal }

    private(set) var state: State = .hidden
    private var previous: State = .split
    private var narrowFraction = 0.4
    private var wideFraction = 0.4

    mutating func toggle() {
        show(state == .hidden ? previous : .hidden)
    }

    mutating func show(_ target: State) {
        if target == .hidden && state != .hidden { previous = state }
        state = target
    }

    struct Space {
        let height: Double
        let wide: Bool
        let compact: Double
        let minimumChat: Double
        let minimumTerminal: Double
        let keyboardFocus: Focus?

        var fitsSplit: Bool { height >= minimumChat + minimumTerminal }
    }

    func height(in space: Space) -> Double {
        guard state != .hidden, space.height > 0 else { return 0 }
        if state == .expanded { return space.height }
        let compact = min(space.compact, max(0, space.height - space.minimumChat))
        if state == .compact { return compact }
        guard space.fitsSplit else {
            return space.keyboardFocus == .conversation ? compact : space.height
        }
        let maximum = space.height - space.minimumChat
        if !space.wide {
            switch space.keyboardFocus {
            case .conversation: return compact
            case .terminal: return maximum
            case nil: break
            }
        }
        let fraction = space.wide ? wideFraction : narrowFraction
        return min(maximum, max(space.minimumTerminal, fraction * space.height))
    }

    func visibleState(in space: Space) -> State {
        let size = height(in: space)
        if size <= 0 { return .hidden }
        if size >= space.height { return .expanded }
        return size <= space.compact ? .compact : .split
    }

    mutating func restore(in space: Space) {
        if space.fitsSplit {
            show(.split)
        } else {
            show(visibleState(in: space) == .expanded ? .hidden : .expanded)
        }
    }

    // Positive UIKit/SwiftUI vertical translations point downwards.
    mutating func settle(in space: Space, translation: Double, projected: Double) {
        guard space.height > 0, state != .hidden else { return }
        let initial = height(in: space)
        let target = initial - translation
        let predicted = initial - projected
        let hideThreshold = min(initial, space.compact) / 2
        if translation > 0 && min(predicted, target) < hideThreshold {
            show(.hidden)
        } else if predicted > space.height - space.minimumChat / 2 ||
                    target > space.height - space.minimumChat / 2 {
            show(.expanded)
        } else if !space.fitsSplit || target < (space.minimumTerminal + space.compact) / 2 {
            show(.compact)
        } else {
            let fraction = max(space.minimumTerminal, min(target, space.height - space.minimumChat)) / space.height
            if space.wide { wideFraction = fraction } else { narrowFraction = fraction }
            show(.split)
        }
    }
}
