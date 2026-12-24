import SwiftUI
import UIKit

// Draw the Mac's grid directly. Never replay escape sequences on the phone.
struct TerminalLiveSurface: UIViewRepresentable {
    static let paper = UIColor(red: 13/255, green: 13/255, blue: 15/255, alpha: 1)

    let viewer: TerminalViewer
    let presentation: UUID
    let compact: Bool
    var paste: () -> Void
    @Binding var focused: Bool
    @ScaledMetric(relativeTo:.body) private var pointSize = 13.0

    init(viewer: TerminalViewer, presentation: UUID, compact: Bool, focused: Binding<Bool>, paste: @escaping () -> Void) {
        self.paste = paste
        self.viewer = viewer
        self.presentation = presentation
        self.compact = compact
        _focused = focused
    }

    func makeUIView(context: Context) -> TerminalGridView { TerminalGridView() }

    func updateUIView(_ view: TerminalGridView, context: Context) {
        view.bind(viewer)
        view.update(screen:viewer.screen, size:pointSize, compact:compact)
        view.resize = { viewer.resize(columns:$0, rows:$1) }
        view.pasteAction = paste
        view.input = { viewer.type($0, key:$1) }
        view.reader.display(viewer, size:pointSize, compact:compact)
        view.focus = { focused = $0 }
        view.interactive = viewer.acceptsInput && !viewer.pasting && !compact
        view.presentation = presentation
        view.pointer = view.interactive ? viewer.pointer(for:presentation) : nil
        view.scrollsApp = view.interactive && viewer.scrollsApp(in:presentation)
        if !focused || !view.interactive { view.dismissInput() }
    }

    static func dismantleUIView(_ view: TerminalGridView, coordinator: ()) {
        view.dismissInput()
    }
}

final class TerminalGridView: UIView, UITextViewDelegate, UIEditMenuInteractionDelegate {
    let reader = TerminalReader()
    private lazy var editMenu = UIEditMenuInteraction(delegate:self)
    var pasteAction: () -> Void = {}
    var input: (String, TerminalAttachment.Key?) -> Void = { _, _ in }
    var resize: (Int, Int) -> Void = { _, _ in }
    var focus: (Bool) -> Void = { _ in }
    var interactive = false
    private weak var boundViewer: TerminalViewer?
    func bind(_ next: TerminalViewer) {
        guard boundViewer !== next else { return }
        interactive = false
        dismissInput()
        editor.unmarkText()
        editor.text = ""
        boundViewer = next
    }

    private var screen: TerminalAttachment.Screen?
    private var compact = false
    private var font = UIFont.monospacedSystemFont(ofSize:13, weight:.regular)
    private var cell = CGSize(width:8, height:16)
    private let editor = TerminalKeyboardView()
    private let bar = TerminalKeyBar()

    override init(frame: CGRect) {
        super.init(frame:frame)
        backgroundColor = TerminalLiveSurface.paper
        isOpaque = true
        clipsToBounds = true
        editor.delegate = self
        editor.autocorrectionType = .no
        editor.autocapitalizationType = .none
        editor.smartQuotesType = .no
        editor.smartDashesType = .no
        editor.smartInsertDeleteType = .no
        editor.spellCheckingType = .no
        editor.keyboardAppearance = .dark
        editor.backgroundColor = .clear
        editor.isScrollEnabled = false
        editor.tintColor = .clear
        editor.textColor = .clear
        editor.accessibilityLabel = "Terminal input"
        editor.direct = { [weak self] text in self?.send(text) }
        editor.navigation = { [weak self] key in self?.sendKey(key) }
        editor.requestPaste = { [weak self] in
            guard let self, self.interactive, self.editor.isFirstResponder else { return }
            self.pasteAction()
        }
        bar.navigate = { [weak self] key, repeating in
            guard let self, !repeating || self.boundViewer?.canRepeatKey == true else { return }
            self.sendKey(key)
        }
        bar.pasteText = { [weak self] in self?.editor.requestPaste() }
        bar.hideKeyboard = { [weak self] in self?.dismissInput() }
        editor.inputAccessoryView = bar
        addSubview(reader)
        addSubview(editor)
        addInteraction(editMenu)
        let press = UILongPressGestureRecognizer(target:self, action:#selector(showEditMenu(_:)))
        let tap = UITapGestureRecognizer(target:self, action:#selector(activate))
        tap.require(toFail:press)
        wheel.isEnabled = false
        addGestureRecognizer(wheel)
        addGestureRecognizer(press)
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func showEditMenu(_ press: UILongPressGestureRecognizer) {
        guard pointer == nil, press.state == .began, !compact, let viewer = boundViewer, viewer.reading == nil else { return }
        viewer.freeze()
        reader.display(viewer, size:font.pointSize, compact:false)
        reader.selectWord(at:press.location(in:reader))
        editMenu.presentEditMenu(with:.init(identifier:nil, sourcePoint:press.location(in:self)))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let viewer = boundViewer else { return nil }
        var actions = reader.selectionActions
        if reader.selectedRange.length > 0 {
            actions.append(UIAction(title:"Copy") { [weak self] _ in self?.reader.copy(nil) })
        }
        guard viewer.acceptsInput else { return UIMenu(children:actions) }
        actions.append(UIAction(title:"Paste", image:UIImage(systemName:"doc.on.clipboard")) {
            [weak self, weak viewer] _ in
            guard let self, let viewer, self.boundViewer === viewer, viewer.acceptsInput else { return }
            self.pasteAction()
        })
        return UIMenu(children:actions)
    }

    private lazy var wheel = UIPanGestureRecognizer(target:self, action:#selector(scrollApp(_:)))
    var presentation: UUID?
    var pointer: TerminalViewer.Pointer?
    var scrollsApp = false {
        didSet {
            reader.isUserInteractionEnabled = !scrollsApp && pointer == nil
            if wheel.isEnabled != scrollsApp { wheel.isEnabled = scrollsApp }
        }
    }

    private func report(_ action: TerminalAttachment.Mouse.Action, at point: CGPoint) {
        guard interactive, !compact, bounds.contains(point),
              let presentation, let viewer = boundViewer, viewer.screen?.snapshot == screen?.snapshot else { return }
        viewer.point(action, x:Int(point.x / cell.width), y:Int(point.y / cell.height), from:presentation)
    }

    @objc private func scrollApp(_ pan: UIPanGestureRecognizer) {
        guard scrollsApp, pan.state == .changed || pan.state == .ended else { return }
        let distance = pan.translation(in:self).y
        guard abs(distance) >= cell.height else { return }
        let steps = Int(distance / cell.height)
        for _ in 0..<min(abs(steps), 4) {
            report(distance > 0 ? .up : .down, at:pan.location(in:self))
        }
        pan.setTranslation(CGPoint(x:0, y:distance.truncatingRemainder(dividingBy:cell.height)), in:self)
    }

    @objc private func activate(_ tap: UITapGestureRecognizer) {
        if pointer == .mouse { report(.tap, at:tap.location(in:self)); return }
        guard pointer == nil else { return }
        if boundViewer?.reading != nil {
            boundViewer?.latest()
            return
        }
        if interactive { editor.becomeFirstResponder() }
    }

    func dismissInput() {
        if editor.isFirstResponder { editor.resignFirstResponder() }
    }

    private func sendKey(_ key: TerminalAttachment.Key) {
        guard interactive, editor.isFirstResponder else { return }
        boundViewer?.latest()
        input("", key)
    }

    private func send(_ text: String) {
        if interactive && editor.isFirstResponder {
            boundViewer?.latest()
            let text = bar.consume(text)
            switch text {
            case "\u{1b}": sendKey(.escape)
            case "\t": sendKey(.tab)
            case "\r": sendKey(.enter)
            case "\u{7f}": sendKey(.backspace)
            default: input(text, nil)
            }
        }
    }

    func textViewDidBeginEditing(_ textView: UITextView) { focus(true) }
    func textViewDidEndEditing(_ textView: UITextView) {
        bar.reset()
        focus(false)
    }
    func textViewDidChange(_ textView: UITextView) {
        guard textView.markedTextRange == nil, let text = textView.text, !text.isEmpty else { return }
        textView.text = ""
        send(text == "\n" ? "\r" : text)
    }

    func update(screen: TerminalAttachment.Screen?, size: CGFloat, compact: Bool) {
        guard screen?.snapshot != self.screen?.snapshot || size != font.pointSize || self.compact != compact else { return }
        self.screen = screen
        self.compact = compact
        font = .monospacedSystemFont(ofSize:size, weight:.regular)
        cell = CGSize(width:("M" as NSString).size(withAttributes:[.font:font]).width, height:ceil(font.lineHeight))
        setNeedsDisplay()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reader.frame = bounds
        reader.restorePosition()
        editor.frame = CGRect(x:0,y:0,width:1,height:1)
        guard !compact, bounds.width > 0, bounds.height > 0 else { return }
        resize(Int(bounds.width / cell.width), Int(bounds.height / cell.height))
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let grid = screen?.grid, let context = UIGraphicsGetCurrentContext() else { return }
        func color(_ code: Int?, _ fallback: UIColor) -> UIColor {
            guard let code else { return fallback }
            let rgb = code < 0 ? grid.palette[-1-code] : code
            return UIColor(red:CGFloat(rgb >> 16) / 255, green:CGFloat((rgb >> 8) & 255) / 255,
                           blue:CGFloat(rgb & 255) / 255, alpha:1)
        }
        let paper = color(grid.background, TerminalLiveSurface.paper)
        let ink = color(grid.foreground, .white)
        paper.setFill()
        context.fill(bounds)
        let bold = UIFont.monospacedSystemFont(ofSize:font.pointSize, weight:.bold)
        let rows = max(1, Int(bounds.height / cell.height))
        let first = compact ? max(0, grid.cursorRow + 1 - rows) : 0
        // Complete the background pass first. Spacer backgrounds must never
        // overwrite the second column of a wide glyph.
        for backgrounds in [true, false] {
            for row in first..<min(grid.rows, first + rows) {
                for col in 0..<min(grid.columns, Int(ceil(bounds.width / cell.width))) {
                    let entry = grid.cells[row * grid.columns + col]
                    let box = CGRect(x:CGFloat(col) * cell.width, y:CGFloat(row-first) * cell.height,
                                     width:cell.width, height:cell.height)
                    let cursor = grid.cursorVisible && row == grid.cursorRow && col == grid.cursorColumn
                    var fg = color(entry.foreground, ink)
                    var bg = color(entry.background, paper)
                    if entry.flags & 16 != 0 { swap(&fg, &bg) }
                    if cursor && grid.cursorStyle == 1 {
                        fg = bg
                        bg = color(grid.cursorColor, ink)
                    }
                    if backgrounds {
                        if entry.background != nil || entry.flags & 16 != 0 || cursor {
                            bg.setFill()
                            context.fill(box)
                        }
                        continue
                    }
                    if entry.width < 2 && entry.flags & 32 == 0 && !entry.text.isEmpty {
                        var attributes: [NSAttributedString.Key:Any] = [
                            .font:entry.flags & 1 == 0 ? font : bold,
                            .foregroundColor:entry.flags & 4 == 0 ? fg : fg.withAlphaComponent(0.6)]
                        if entry.flags & 2 != 0 { attributes[.obliqueness] = 0.2 }
                        if entry.flags & 64 != 0 { attributes[.strikethroughStyle] = 1 }
                        if entry.underline != 0 {
                            attributes[.underlineStyle] = entry.underline == 2 ? 9 : 1
                            attributes[.underlineColor] = color(entry.underlineColor, fg)
                        }
                        (entry.text as NSString).draw(at:box.origin, withAttributes:attributes)
                    }
                    if cursor && grid.cursorStyle == 3 {
                        color(grid.cursorColor, ink).setStroke()
                        context.stroke(box.insetBy(dx:0.5, dy:0.5))
                    } else if cursor && grid.cursorStyle != 1 {
                        color(grid.cursorColor, ink).setFill()
                        context.fill(grid.cursorStyle == 0
                            ? CGRect(x:box.minX, y:box.minY, width:2, height:box.height)
                            : CGRect(x:box.minX, y:box.maxY-2, width:box.width, height:2))
                    }
                }
            }
        }
    }
}

private final class TerminalKeyboardView: UITextView {
    var navigation: (TerminalAttachment.Key) -> Void = { _ in }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard markedTextRange == nil else { return super.pressesBegan(presses, with:event) }
        let keys: [UIKeyboardHIDUsage:TerminalAttachment.Key] = [
            .keyboardUpArrow:.up, .keyboardDownArrow:.down, .keyboardLeftArrow:.left, .keyboardRightArrow:.right,
            .keyboardPageUp:.pageUp, .keyboardPageDown:.pageDown, .keyboardHome:.home, .keyboardEnd:.end,
            .keyboardEscape:.escape, .keyboardTab:.tab
        ]
        var other = presses
        for press in presses {
            guard let key = press.key, key.modifierFlags.intersection([.command,.control,.alternate,.shift]).isEmpty,
                  let mapped = keys[key.keyCode] else { continue }
            navigation(mapped)
            other.remove(press)
        }
        if !other.isEmpty { super.pressesBegan(other, with:event) }
    }

    var direct: (String) -> Void = { _ in }
    override func deleteBackward() {
        if hasText || markedTextRange != nil { super.deleteBackward() }
        else { direct("\u{7f}") }
    }

    // Clipboard input must go through the explicit terminal paste workflow.
    var requestPaste: () -> Void = {}
    override func paste(_ sender: Any?) { requestPaste() }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) || super.canPerformAction(action, withSender:sender)
    }
}
