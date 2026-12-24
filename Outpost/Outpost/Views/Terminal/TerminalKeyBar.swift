import UIKit

/// Keep navigation under the thumb, with less frequent commands on More.
final class TerminalKeyBar: UIInputView {
    typealias Key = TerminalAttachment.Key
    var navigate: (Key, Bool) -> Void = { _, _ in }
    var pasteText: () -> Void = {}
    var hideKeyboard: () -> Void = {}
    private let row = UIStackView()
    private let control = TerminalBarButton(type: .custom)
    private let clipboard = TerminalBarButton(type: .custom)
    private var repeating: Task<Void, Never>?

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: 52), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        overrideUserInterfaceStyle = .dark
        row.distribution = .fillEqually
        addSubview(row)
        let escape = key("Escape", title: "Esc")
        escape.addAction(UIAction { [weak self] _ in self?.press(.escape) }, for: .primaryActionTriggered)
        let tab = key("Tab", symbol: "arrow.right.to.line")
        tab.addAction(UIAction { [weak self] _ in self?.press(.tab) }, for: .primaryActionTriggered)
        configure(control, label: "Control", title: "Ctrl")
        control.accessibilityHint = "Applies to the next letter you type."
        control.addAction(UIAction { [weak self] _ in self?.control.isSelected.toggle() }, for: .primaryActionTriggered)

        for (name, direction) in [("Left", Key.left), ("Up", .up), ("Down", .down), ("Right", .right)] {
            let arrow = key(name + " arrow", symbol: "arrow." + name.lowercased())
            arrow.addAction(UIAction { [weak self] _ in self?.start(direction) }, for: .touchDown)
            arrow.addAction(UIAction { [weak self] _ in self?.stop() },
                            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
            arrow.activate = { [weak self] in self?.press(direction) }
        }
        configure(clipboard, label: "Paste", title: nil)
        clipboard.setImage(UIImage(systemName: "doc.on.clipboard"), for: .normal)
        clipboard.addAction(UIAction { [weak self] _ in
            self?.reset()
            self?.pasteText()
        }, for: .primaryActionTriggered)
        let more = key("More terminal keys", symbol: "ellipsis")
        more.showsMenuAsPrimaryAction = true
        more.menu = UIMenu(children: [
            UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                self?.reset()
                self?.pasteText()
            }
        ] + [("Home", Key.home), ("End", .end), ("Page Up", .pageUp), ("Page Down", .pageDown)].map { name, key in
            UIAction(title: name) { [weak self] _ in self?.press(key) }
        })
        let hide = key("Hide keyboard", symbol: "keyboard.chevron.compact.down")
        hide.addAction(UIAction { [weak self] _ in self?.hideKeyboard() }, for: .primaryActionTriggered)
        NotificationCenter.default.addObserver(self, selector: #selector(reset),
                                               name: UIApplication.willResignActiveNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let area = safeAreaLayoutGuide.layoutFrame
        clipboard.isHidden = area.width < 448
        let width = min(600, area.width - 8)
        row.frame = CGRect(x: area.midX - width / 2, y: 4, width: max(0, width), height: 44)
    }

    private func key(_ label: String, title: String? = nil, symbol: String? = nil) -> TerminalBarButton {
        let button = TerminalBarButton(type: .custom)
        configure(button, label: label, title: title)
        if let symbol {
            button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(
                pointSize: 16, weight: .semibold)), for: .normal)
        }
        return button
    }

    private func configure(_ button: TerminalBarButton, label: String, title: String?) {
        button.accessibilityLabel = label
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.tintColor = .white
        row.addArrangedSubview(button)
    }

    func consume(_ text: String) -> String {
        guard control.isSelected else { return text }
        reset()
        guard text.utf8.count == 1, let byte = text.utf8.first,
              (64...95).contains(byte) || (97...122).contains(byte) else { return text }
        return String(UnicodeScalar(byte & 31))
    }

    private func press(_ key: Key) {
        reset()
        navigate(key, false)
    }

    private func start(_ key: Key) {
        press(key)
        repeating = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            while !Task.isCancelled, self?.window != nil {
                self?.navigate(key, true)
                try? await Task.sleep(for: .milliseconds(85))
            }
        }
    }

    private func stop() {
        repeating?.cancel()
        repeating = nil
    }

    @objc func reset() {
        stop()
        control.isSelected = false
    }
}

private final class TerminalBarButton: UIButton {
    private let cap = CALayer()
    var activate: (() -> Void)?

    override var isHighlighted: Bool { didSet { updateCap() } }
    override var isSelected: Bool { didSet { updateCap() } }

    override func layoutSubviews() {
        super.layoutSubviews()
        if cap.superlayer == nil {
            cap.cornerRadius = 9
            cap.cornerCurve = .continuous
            layer.insertSublayer(cap, at: 0)
        }
        updateCap()
    }

    private func updateCap() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cap.frame = bounds.insetBy(dx: 2, dy: 3)
        cap.backgroundColor = (isSelected ? UIColor.systemBlue :
            UIColor(white: 1, alpha: isHighlighted ? 0.36 : 0.14)).cgColor
        CATransaction.commit()
    }

    override func accessibilityActivate() -> Bool {
        guard let activate else { return super.accessibilityActivate() }
        activate()
        return true
    }
}
