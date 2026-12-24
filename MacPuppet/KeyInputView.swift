import UIKit
import RoyalVNCKit

/// Invisible view that owns the iOS keyboard while connected. Typed text is
/// sent to the Mac as key presses; the bar above the keyboard adds keys iOS
/// doesn't have (Esc, Tab, arrows) and sticky modifiers: tap ⌘ then C to
/// send ⌘C. Modifiers release after the next key.
///
/// It keeps a hidden copy of the text typed since the Mac's caret last moved
/// some other way, so iOS can edit it the way it edits a text field: dictation
/// revises words it already inserted, and holding delete removes whole words.
/// Each edit is replayed on the Mac with arrows, deletes and typing. Dragging
/// on the space bar sends arrow keys.
final class KeyInputView: UIView, UITextInput {
    enum Modifier: CaseIterable {
        case control, option, shift, command

        var key: VNCKeyCode {
            switch self {
            case .control: .control
            case .option: .option
            case .shift: .shift
            case .command: .command
            }
        }

        var label: String {
            switch self {
            case .control: "⌃"
            case .option: "⌥"
            case .shift: "⇧"
            case .command: "⌘"
            }
        }
    }

    private weak var input: RemoteInput?
    private var sticky: Set<Modifier> = [] {
        didSet {
            for (modifier, button) in modifierButtons {
                button.isSelected = sticky.contains(modifier)
            }
        }
    }
    private var modifierButtons: [Modifier: UIButton] = [:]
    private(set) lazy var keyBar: UIView = makeBar()

    // The hidden copy. Offsets are UTF-16, as UIKit's are.
    private var document = ""
    private var selection = NSRange(location: 0, length: 0)
    private var marked: NSRange?
    /// What the Mac has where the copy is, and where its caret is in that.
    /// It catches up with `document` once iOS finishes its current round of
    /// edits, so a phrase deleted and put back in one go never reaches the Mac.
    private var macText = ""
    private var macCaret = 0
    private var syncQueued = false
    private var forgetQueued = false

    /// Finger travel on the space bar per arrow key: about a character across
    /// and a line down, as in an iOS text field.
    private static let cursorStep = CGSize(width: 9, height: 20)
    private var floatingStart: CGPoint?
    private var floatingSteps = (columns: 0, rows: 0)

    weak var inputDelegate: (any UITextInputDelegate)?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)

    // Plain keystrokes: no autocorrect or smart punctuation rewriting what you type.
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var inlinePredictionType: UITextInlinePredictionType = .no

    init(input: RemoteInput) {
        self.input = input
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var canBecomeFirstResponder: Bool { true }
    /// Called after the keyboard is shown or hidden.
    var onVisibilityChange: (() -> Void)?

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        if !isFirstResponder { forgetText() }
        let changed = super.becomeFirstResponder()
        if changed { onVisibilityChange?() }
        return changed
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let changed = super.resignFirstResponder()
        if changed { onVisibilityChange?() }
        return changed
    }
    /// Keeps iOS from taking three-finger swipes as undo and redo.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    // Only helper sessions have clipboard transport. In Rescue these remain
    // ordinary shortcuts on the Mac.
    override var keyCommands: [UIKeyCommand]? {
        guard input is VideoSession else { return nil }
        return ["c", "v"].map { letter in
            let command = UIKeyCommand(input: letter, modifierFlags: [.command, .alternate],
                                       action: #selector(clipboardCommand(_:)))
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    @objc private func clipboardCommand(_ command: UIKeyCommand) {
        transferClipboard(copy: command.input == "c")
    }

    private func transferClipboard(copy: Bool) {
        syncMac()
        sticky.removeAll()
        (input as? VideoSession)?.transferClipboard(copy: copy)
        queueForget()
    }

    // MARK: UIKeyInput

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard sticky.isEmpty else {
            if sticky == [.command, .option], input is VideoSession {
                switch text.lowercased() {
                case "c": return transferClipboard(copy: true)
                case "v": return transferClipboard(copy: false)
                default: break
                }
            }
            // A shortcut such as ⌘C rather than text.
            for character in text { press(keys(for: character)) }
            return
        }
        edit(marked ?? selection, with: text)
        marked = nil
    }

    func deleteBackward() {
        guard sticky.isEmpty else { return press([.delete]) }
        if let range = marked ?? (selection.length > 0 ? selection : nil) {
            edit(range, with: "")
        } else if selection.location > 0 {
            let ns = document as NSString
            edit(ns.rangeOfComposedCharacterSequence(at: selection.location - 1), with: "")
        } else {
            // Nothing typed here yet, but the Mac may have text before its caret.
            syncMac()
            moveMacCaret(to: 0)
            tap(.delete)
        }
        marked = nil
    }

    // MARK: Sending

    /// Sends keys with the sticky modifiers. The Mac's caret may go anywhere,
    /// so the hidden copy no longer matches what's around it.
    func press(_ keys: [VNCKeyCode], with extraModifiers: Set<Modifier> = []) {
        guard let input, !keys.isEmpty else { return }
        syncMac()
        let held = Modifier.allCases.filter { sticky.contains($0) || extraModifiers.contains($0) }.map(\.key)

        held.forEach { input.keyDown($0) }
        for key in keys {
            input.keyDown(key)
            input.keyUp(key)
        }
        held.reversed().forEach { input.keyUp($0) }

        if !sticky.isEmpty { sticky.removeAll() }
        queueForget()
    }

    private func tap(_ key: VNCKeyCode, times: Int = 1) {
        guard let input else { return }
        for _ in 0..<max(times, 0) {
            input.keyDown(key)
            input.keyUp(key)
        }
    }

    private func keys(for character: Character) -> [VNCKeyCode] {
        switch character {
        case "\n", "\r": [.return]
        case "\t": [.tab]
        default: VNCKeyCode.keyCodesFrom(characters: String(character))
        }
    }

    // MARK: Hidden copy

    /// Replaces `range` of the hidden copy; the Mac follows after this round of edits.
    private func edit(_ range: NSRange, with replacement: String) {
        let range = clamped(range)
        document = (document as NSString).replacingCharacters(in: range, with: replacement)
        selection = NSRange(location: range.location + (replacement as NSString).length, length: 0)
        guard !syncQueued else { return }
        syncQueued = true
        DispatchQueue.main.async { [weak self] in self?.syncMac() }
    }

    /// Brings the Mac from `macText` to `document`, retyping only the part that
    /// differs: dictation often rewrites a whole phrase to change one word, and
    /// that should retype from that word, not the whole phrase.
    private func syncMac() {
        syncQueued = false
        let old = Array(macText), new = Array(document)
        guard old != new else { return }
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }

        // Arrow to the end of the differing part, delete it, type its replacement.
        moveMacCaret(to: String(old[..<(old.count - suffix)]).utf16.count)
        tap(.delete, times: old.count - suffix - prefix)
        for character in new[prefix..<(new.count - suffix)] {
            for key in keys(for: character) { tap(key) }
        }
        macText = document
        macCaret = String(new[..<(new.count - suffix)]).utf16.count
    }

    /// Arrows the Mac's caret to a UTF-16 offset in `macText`.
    private func moveMacCaret(to target: Int) {
        let mac = macText as NSString
        let target = min(max(target, 0), mac.length)
        let span = NSRange(location: min(target, macCaret), length: abs(target - macCaret))
        let count = span.length == 0 ? 0 : mac.substring(with: span).count
        tap(target > macCaret ? .rightArrow : .leftArrow, times: count)
        macCaret = target
    }

    // MARK: Mic button dictation

    /// Where the mic button's words sit in the hidden copy, and the space put
    /// before them.
    private var dictation: (start: Int, length: Int, lead: String)?
    /// Called when the Mac's caret moves some other way mid-dictation, a click
    /// say, so the words can no longer be revised there.
    var onDictationInterrupted: (() -> Void)?

    /// Puts `text`, everything heard so far, in place of what was heard before.
    /// Only the words that changed are retyped on the Mac.
    func dictate(_ text: String) {
        let current = dictation ?? {
            let start = selection.location
            let before = start > 0 ? (document as NSString).substring(with: NSRange(location: start - 1, length: 1)) : ""
            let lead = before.isEmpty || before.rangeOfCharacter(from: .whitespacesAndNewlines) != nil ? "" : " "
            return (start, selection.length, lead)
        }()
        let words = text.isEmpty ? "" : current.lead + text
        edit(NSRange(location: current.start, length: current.length), with: words)
        dictation = (current.start, (words as NSString).length, current.lead)
    }

    func endDictation() {
        dictation = nil
    }

    /// Empties the hidden copy, telling iOS so it drops what it knew.
    func forgetText() {
        forgetQueued = false
        syncMac()
        if dictation != nil {
            dictation = nil
            onDictationInterrupted?()
        }
        macText = ""
        macCaret = 0
        guard !document.isEmpty || selection.location != 0 || selection.length != 0 || marked != nil else {
            return
        }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        document = ""
        selection = NSRange(location: 0, length: 0)
        marked = nil
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
    }

    /// Forgets after the current keyboard callback returns, since telling iOS
    /// the text changed from inside one of its own edits can confuse it.
    private func queueForget() {
        guard !forgetQueued else { return }
        forgetQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.forgetQueued else { return }
            self.forgetText()
        }
    }

    private var length: Int { (document as NSString).length }

    private func clamped(_ range: NSRange) -> NSRange {
        let start = min(max(range.location, 0), length)
        let end = min(max(range.location + range.length, start), length)
        return NSRange(location: start, length: end - start)
    }

    // MARK: Key bar

    private func makeBar() -> UIView {
        var items: [UIView] = [
            key("esc") { $0.press([.escape]) },
            key("tab") { $0.press([.tab]) },
        ]
        for modifier in Modifier.allCases.reversed() {
            let button = key(modifier.label, toggle: true) { view in
                if view.sticky.contains(modifier) {
                    view.sticky.remove(modifier)
                } else {
                    view.sticky.insert(modifier)
                }
            }
            modifierButtons[modifier] = button
            items.append(button)
        }
        items += [
            key(symbol: "arrow.left") { $0.press([.leftArrow]) },
            key(symbol: "arrow.up") { $0.press([.upArrow]) },
            key(symbol: "arrow.down") { $0.press([.downArrow]) },
            key(symbol: "arrow.right") { $0.press([.rightArrow]) },
        ]

        let stack = UIStackView(arrangedSubviews: items)
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor, constant: -12),
        ])
        return scroll
    }

    private func key(_ title: String? = nil,
                     symbol: String? = nil,
                     toggle: Bool = false,
                     action: @escaping (KeyInputView) -> Void) -> UIButton {
        let button = UIButton(primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            UIDevice.current.playInputClick()
            action(self)
        })
        button.configurationUpdateHandler = { button in
            var config: UIButton.Configuration = (toggle && button.isSelected) ? .filled() : .gray()
            config.baseForegroundColor = button.isSelected ? .black : .white
            if button.isSelected { config.baseBackgroundColor = .systemCyan }
            config.title = title
            if let symbol { config.image = UIImage(systemName: symbol) }
            config.cornerStyle = .medium
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)
            button.configuration = config
        }
        button.setNeedsUpdateConfiguration()
        return button
    }
}

extension KeyInputView: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

// MARK: - UITextInput

/// A position in the hidden copy, as a UTF-16 offset.
private final class TextOffset: UITextPosition {
    let value: Int
    init(_ value: Int) { self.value = value }
}

private final class TextSpan: UITextRange {
    let range: NSRange
    init(_ range: NSRange) { self.range = range }
    override var start: UITextPosition { TextOffset(range.location) }
    override var end: UITextPosition { TextOffset(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
}

extension KeyInputView {
    private func offset(_ position: UITextPosition) -> Int {
        min(max((position as? TextOffset)?.value ?? 0, 0), length)
    }

    private func nsRange(_ range: UITextRange) -> NSRange {
        let start = offset(range.start), end = offset(range.end)
        return NSRange(location: min(start, end), length: abs(end - start))
    }

    func text(in range: UITextRange) -> String? {
        (document as NSString).substring(with: clamped(nsRange(range)))
    }

    func replace(_ range: UITextRange, withText text: String) {
        edit(nsRange(range), with: text)
        marked = nil
    }

    /// iOS moves this when it likes, the space bar trackpad included. It only
    /// reaches the Mac with the next edit, which arrows there first.
    var selectedTextRange: UITextRange? {
        get { TextSpan(selection) }
        set { if let newValue { selection = clamped(nsRange(newValue)) } }
    }

    var markedTextRange: UITextRange? { marked.map(TextSpan.init) }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard sticky.isEmpty else { return insertText(markedText ?? "") }
        let range = clamped(marked ?? selection)
        let text = markedText ?? ""
        edit(range, with: text)
        let textLength = (text as NSString).length
        marked = textLength > 0 ? NSRange(location: range.location, length: textLength) : nil
        let start = range.location + min(selectedRange.location, textLength)
        selection = clamped(NSRange(location: start, length: selectedRange.length))
    }

    func unmarkText() { marked = nil }

    // While dictation finishes its last words, iOS holds the spot with this.
    // Without it, iOS types spaces as the placeholder, which reach the Mac
    // and are deleted a moment later.
    var insertDictationResultPlaceholder: Any { NSObject() }
    func frame(forDictationResultPlaceholder placeholder: Any) -> CGRect { caretRect(for: endOfDocument) }
    func removeDictationResultPlaceholder(_ placeholder: Any, willInsertResult: Bool) {}

    var beginningOfDocument: UITextPosition { TextOffset(0) }
    var endOfDocument: UITextPosition { TextOffset(length) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        let from = offset(fromPosition), to = offset(toPosition)
        return TextSpan(NSRange(location: min(from, to), length: abs(to - from)))
    }

    func position(from position: UITextPosition, offset delta: Int) -> UITextPosition? {
        let target = offset(position) + delta
        return (0...length).contains(target) ? TextOffset(target) : nil
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset delta: Int) -> UITextPosition? {
        switch direction {
        case .left: self.position(from: position, offset: -delta)
        case .right: self.position(from: position, offset: delta)
        default: nil  // No lines to move between.
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let a = offset(position), b = offset(other)
        return a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        offset(toPosition) - offset(from)
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        switch direction {
        case .left, .up: range.start
        default: range.end
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        switch direction {
        case .left, .up: textRange(from: beginningOfDocument, to: position)
        default: textRange(from: position, to: endOfDocument)
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .natural
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // Nothing is drawn, but iOS places the dictation and cursor indicators by these.
    func firstRect(for range: UITextRange) -> CGRect { caretRect(for: range.start) }
    func caretRect(for position: UITextPosition) -> CGRect { CGRect(x: 0, y: 0, width: 2, height: 20) }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

    /// Without layout, every point maps to the caret, so iOS doesn't move it.
    func closestPosition(to point: CGPoint) -> UITextPosition? { TextOffset(NSMaxRange(selection)) }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        TextOffset(min(max(NSMaxRange(selection), offset(range.start)), offset(range.end)))
    }

    func characterRange(at point: CGPoint) -> UITextRange? { nil }

    // MARK: Space bar trackpad

    func beginFloatingCursor(at point: CGPoint) {
        floatingStart = point
        floatingSteps = (0, 0)
    }

    func updateFloatingCursor(at point: CGPoint) {
        guard let start = floatingStart else { return }
        syncMac()
        let columns = Int((point.x - start.x) / Self.cursorStep.width)
        let rows = Int((point.y - start.y) / Self.cursorStep.height)
        let across = columns - floatingSteps.columns, down = rows - floatingSteps.rows
        tap(across > 0 ? .rightArrow : .leftArrow, times: abs(across))
        tap(down > 0 ? .downArrow : .upArrow, times: abs(down))
        floatingSteps = (columns, rows)
    }

    func endFloatingCursor() {
        let moved = floatingSteps != (0, 0)
        floatingStart = nil
        if moved { queueForget() }
    }
}
