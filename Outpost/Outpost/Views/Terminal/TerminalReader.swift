import UIKit

// A native, selectable reading surface. Its pan gesture never becomes PTY input.
// Keep the same scroll view through the first drag so UIKit retains its velocity.
final class TerminalReader: UITextView, UITextViewDelegate {
    private weak var viewer: TerminalViewer?
    private var identity: UUID?
    private var selectionRequest: UUID?
    private var prepended = 0
    private var applying = false
    private var returningToLive = false
    private var lastBounds = CGSize.zero

    init() {
        super.init(frame:.zero, textContainer:nil)
        isEditable = false
        isSelectable = false
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        textContainer.lineBreakMode = .byCharWrapping
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
        scrollsToTop = false
        delegate = self
        accessibilityLabel = "Terminal output"
    }

    required init?(coder: NSCoder) { nil }

    func display(_ model: TerminalViewer, size: CGFloat, compact: Bool) {
        viewer = model
        isHidden = compact
        guard let reading = model.reading else {
            if identity != nil {
                identity = nil
                text = ""
                backgroundColor = .clear
                isSelectable = false
            }
            return
        }
        guard !compact else { return }
        let length = reading.text.utf16.count
        if identity == reading.id, textStorage.length == length, font?.pointSize == size {
            if selectionRequest != reading.selectionRequest, let range = reading.selection {
                selectionRequest = reading.selectionRequest
                selectedRange = range
                if reading.moveToMatch { scrollRangeToVisible(range) }
            }
            return
        }
        let showMatch = selectionRequest != reading.selectionRequest && reading.moveToMatch
        selectionRequest = reading.selectionRequest
        applying = true
        defer { applying = false }
        let fresh = identity != reading.id
        identity = reading.id
        isSelectable = true
        backgroundColor = TerminalLiveSurface.paper
        let attributes: [NSAttributedString.Key:Any] = [
            .font:UIFont.monospacedSystemFont(ofSize:size, weight:.regular), .foregroundColor:UIColor.white
        ]
        if fresh || font?.pointSize != size {
            attributedText = NSAttributedString(string:reading.text, attributes:attributes)
        } else {
            let text = reading.text as NSString
            let leading = reading.prepended - prepended
            if leading > 0 {
                textStorage.insert(NSAttributedString(string:text.substring(to:leading), attributes:attributes), at:0)
            }
            if textStorage.length < length {
                textStorage.append(NSAttributedString(string:text.substring(from:textStorage.length), attributes:attributes))
            }
        }
        prepended = reading.prepended
        if let range = reading.selection, NSMaxRange(range) <= length { selectedRange = range }
        layoutIfNeeded()
        position(reading)
        if showMatch { scrollRangeToVisible(selectedRange) }
    }

    private func position(_ reading: TerminalViewer.Reading) {
        lastBounds = bounds.size
        let bottom = max(0, contentSize.height - bounds.height)
        if let top = reading.top, let anchor = position(from:beginningOfDocument, offset:top) {
            contentOffset.y = min(bottom, max(0, caretRect(for:anchor).minY + reading.pixelOffset))
        } else {
            contentOffset.y = bottom
        }
    }

    func restorePosition() {
        guard lastBounds != bounds.size, let reading = viewer?.reading, reading.id == identity else { return }
        applying = true
        layoutIfNeeded()
        position(reading)
        applying = false
    }

    func selectWord(at location: CGPoint) {
        guard let point = closestPosition(to:location) else { return }
        selectedTextRange = tokenizer.rangeEnclosingPosition(point, with:.word, inDirection:UITextDirection.storage(.forward))
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        returningToLive = identity != nil && panGestureRecognizer.velocity(in:self).y < 0
        guard let viewer, identity == nil, panGestureRecognizer.velocity(in:self).y > 0 else { return }
        guard let screen = viewer.screen, let first = screen.first,
              first.line > (screen.oldest ?? first.line) || first.part > 0 else { return }
        viewer.freeze()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { followIfAtBottom() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        followIfAtBottom()
    }

    private func followIfAtBottom() {
        guard returningToLive, let viewer, let reading = viewer.reading, identity == reading.id,
              reading.next == nil, selectedRange.length == 0, !reading.selectingAll,
              contentOffset.y >= max(0, contentSize.height - bounds.height) - 1 else { return }
        viewer.latest()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !applying, let viewer, let identity, viewer.reading?.id == identity else { return }
        guard lastBounds == bounds.size, viewer.reading?.text.utf16.count == textStorage.length,
              let point = closestPosition(to:CGPoint(x:1, y:max(0, contentOffset.y) + 1)) else { return }
        viewer.rememberReading(id:identity, top:offset(from:beginningOfDocument, to:point),
                               pixels:contentOffset.y - caretRect(for:point).minY, selection:selectedRange)
        if contentOffset.y < bounds.height { viewer.older() }
        if contentOffset.y + 2 * bounds.height > contentSize.height { viewer.newer() }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(selectAll(_:)), viewer?.reading?.incomplete == true { return false }
        return super.canPerformAction(action, withSender:sender)
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                  suggestedActions: [UIMenuElement]) -> UIMenu? {
        return UIMenu(children:suggestedActions + selectionActions)
    }

    var selectionActions: [UIMenuElement] {
        guard let viewer, let reading = viewer.reading else { return [] }
        if !reading.incomplete {
            return [UIAction(title:"Select All") { [weak viewer] _ in viewer?.selectAllRetained() }]
        }
        let loaded = UIAction(title:"Select All Loaded") { [weak self] _ in
            guard let self else { return }
            self.selectedRange = NSRange(location:0, length:self.textStorage.length)
        }
        guard reading.notice == nil, viewer.canPage else { return [loaded] }
        let retained = UIAction(title:"Select All Retained") { [weak viewer] _ in viewer?.selectAllRetained() }
        return [loaded, retained]
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        scrollViewDidScroll(textView)
    }
}
