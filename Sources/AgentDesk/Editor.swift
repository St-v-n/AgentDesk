import SwiftUI

/// 저장하지 않은 편집 내용. 다른 파일이나 탭을 보고 와도 유지된다.
@MainActor
final class EditorStore: ObservableObject {
    struct Buffer: Equatable {
        var text: String
        /// 편집을 시작할 때 디스크에 있던 내용
        var original: String
    }
    @Published var buffers: [String: Buffer] = [:]
    @Published var error: String?

    static func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).flatMap { String(data: $0, encoding: .utf8) }
    }

    func edit(_ path: String, text: String, disk: String) {
        let original = buffers[path]?.original ?? disk
        buffers[path] = text == original ? nil : Buffer(text: text, original: original)
    }

    func save(_ path: String, overwrite: Bool) -> Bool {
        guard let buffer = buffers[path] else { return true }
        if !overwrite, Self.read(path) != buffer.original { return false }
        do {
            // 원자적 쓰기는 파일을 새로 만들어 권한과 심볼릭 링크를 잃으므로 제자리에 쓴다.
            try Data(buffer.text.utf8).write(to: URL(fileURLWithPath: path))
            buffers[path] = nil
            error = nil
            return true
        } catch {
            self.error = "저장하지 못했습니다: \(error.localizedDescription)"
            return false
        }
    }
}

struct CodeEditor: NSViewRepresentable {
    let path: String
    let text: String
    let line: Int?
    let isEditable: Bool
    let fontSize: Double
    let wraps: Bool
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // 줄 번호를 그리려면 NSLayoutManager가 필요해 TextKit 1을 명시적으로 만든다.
        let storage = NSTextStorage(), layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 8
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let view = NSTextView(frame: .zero, textContainer: container)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = true
        view.autoresizingMask = [.width]
        view.textColor = .textColor
        view.backgroundColor = .textBackgroundColor
        view.textContainerInset = NSSize(width: 0, height: 6)
        view.isRichText = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.setAccessibilityLabel("코드 편집기")
        view.delegate = context.coordinator

        let scroll = EditorScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.documentView = view
        let ruler = LineNumberRuler(view, scroll: scroll)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator, view = scroll.documentView as! NSTextView
        let newFile = coordinator.path != path
        coordinator.parent = self
        view.isEditable = isEditable
        if coordinator.fontSize != fontSize {
            coordinator.fontSize = fontSize
            view.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
            scroll.verticalRulerView?.needsDisplay = true
        }
        if coordinator.wraps != wraps {
            coordinator.wraps = wraps
            view.isHorizontallyResizable = !wraps
            view.textContainer?.widthTracksTextView = wraps
            if !wraps { view.textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude) }
            scroll.hasHorizontalScroller = !wraps
            (scroll as? EditorScrollView)?.wraps = wraps
            if !wraps { view.sizeToFit() }
            Coordinator.scroll(scroll, to: NSPoint(x: -.greatestFiniteMagnitude, y: scroll.contentView.bounds.origin.y))
            scroll.verticalRulerView?.needsDisplay = true
        }
        if newFile || (view.string != text && !view.hasMarkedText()) {
            let selection = view.selectedRange(), origin = scroll.contentView.bounds.origin
            view.string = text
            view.undoManager?.removeAllActions(withTarget: view.textStorage!)
            coordinator.path = path
            coordinator.highlight(view)
            let length = (text as NSString).length
            view.setSelectedRange(newFile ? NSRange(location: 0, length: 0) : NSRange(location: min(selection.location, length), length: 0))
            view.layoutManager?.ensureLayout(for: view.textContainer!)
            Coordinator.scroll(scroll, to: newFile ? nil : origin)
            scroll.verticalRulerView?.needsDisplay = true
        }
        if newFile || coordinator.line != line {
            coordinator.line = line
            if let line { DispatchQueue.main.async { coordinator.reveal(line, in: view) } }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        var path = ""
        var line: Int?
        var fontSize = 0.0
        var wraps = false
        private var pending: DispatchWorkItem?
        init(_ parent: CodeEditor) { self.parent = parent }

        /// 임시 속성으로 칠해서 되돌리기 기록과 원문에 영향을 주지 않는다.
        func highlight(_ view: NSTextView) {
            guard let layout = view.layoutManager else { return }
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: (view.string as NSString).length))
            for token in CodeHTML.tokens(view.string, language: CodeHTML.language(of: parent.path)) {
                layout.addTemporaryAttribute(.foregroundColor, value: CodeColors.tokens[token.kind - 1], forCharacterRange: token.range)
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.onChange(view.string)
            view.enclosingScrollView?.verticalRulerView?.needsDisplay = true
            pending?.cancel()
            let work = DispatchWorkItem { [weak self, weak view] in if let view { self?.highlight(view) } }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }

        func reveal(_ line: Int, in view: NSTextView) {
            let text = view.string as NSString
            var start = 0
            for _ in 1..<max(line, 1) {
                let next = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0)))
                if next >= text.length { break }
                start = next
            }
            var end = 0
            text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
            let range = NSRange(location: start, length: end - start)
            view.setSelectedRange(range)
            guard let layout = view.layoutManager, let container = view.textContainer, let scroll = view.enclosingScrollView else { return }
            let rect = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
            let height = scroll.contentView.bounds.height
            let y = min(max(0, rect.midY - height / 2), max(0, view.frame.height - height))
            Self.scroll(scroll, to: NSPoint(x: -.greatestFiniteMagnitude, y: y))
        }

        /// 줄 번호 영역만큼 왼쪽 끝이 0보다 작을 수 있어, 스크롤 뷰가 허용하는 범위로 맞춘다. nil이면 맨 처음으로.
        static func scroll(_ scroll: NSScrollView, to point: NSPoint?) {
            let clip = scroll.contentView
            scroll.tile()
            let target = NSPoint(x: max(point?.x ?? -100_000, -100_000), y: point?.y ?? -100_000)
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            let text = view.string as NSString
            switch selector {
            case #selector(NSResponder.insertTab(_:)):
                view.insertText(Self.indentUnit(view.string), replacementRange: view.selectedRange())
                return true
            case #selector(NSResponder.insertNewline(_:)):
                // 윗줄의 들여쓰기와 파일의 줄바꿈 방식을 따른다.
                let cursor = view.selectedRange().location
                let start = text.lineRange(for: NSRange(location: cursor, length: 0)).location
                let indent = text.substring(with: NSRange(location: start, length: cursor - start)).prefix { $0 == " " || $0 == "\t" }
                view.insertText((view.string.contains("\r\n") ? "\r\n" : "\n") + indent, replacementRange: view.selectedRange())
                return true
            default: return false
            }
        }

        static func indentUnit(_ text: String) -> String {
            guard let match = text.firstMatch(of: /(?:^|\n)(\t| {2,8})\S/) else { return "    " }
            return String(match.1)
        }
    }
}

/// 줄바꿈을 켜면 글 폭을 줄 번호를 뺀 보이는 폭에 맞춘다.
final class EditorScrollView: NSScrollView {
    var wraps = false { didSet { tile() } }
    override func tile() {
        super.tile()
        guard wraps, let view = documentView else { return }
        let width = contentView.bounds.width - contentView.contentInsets.left - contentView.contentInsets.right
        if width > 0, abs(view.frame.width - width) > 0.5 { view.setFrameSize(NSSize(width: width, height: view.frame.height)) }
    }
}

final class LineNumberRuler: NSRulerView {
    private weak var text: NSTextView?

    init(_ text: NSTextView, scroll: NSScrollView) {
        self.text = text
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = text
        ruleThickness = 44
        clipsToBounds = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }
    required init(coder: NSCoder) { fatalError("사용하지 않음") }
    @objc private func refresh() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let text, let layout = text.layoutManager, let container = text.textContainer else { return }
        let string = text.string as NSString
        let visible = layout.characterRange(forGlyphRange: layout.glyphRange(forBoundingRect: text.visibleRect, in: container), actualGlyphRange: nil)
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]
        let offset = convert(NSPoint.zero, from: text).y + text.textContainerOrigin.y
        func draw(_ number: Int, _ y: CGFloat, _ height: CGFloat) {
            let label = "\(number)" as NSString, size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 6, y: y + offset + (height - size.height) / 2), withAttributes: attributes)
        }
        var number = 1, position = 0
        // 줄 수는 화면 위쪽까지 빠르게 센 뒤 보이는 줄만 그린다.
        while position < visible.location {
            let next = NSMaxRange(string.lineRange(for: NSRange(location: position, length: 0)))
            if next > visible.location || next <= position { break }
            position = next
            number += 1
        }
        while position < string.length, position <= NSMaxRange(visible) {
            let range = string.lineRange(for: NSRange(location: position, length: 0))
            let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: range.location), effectiveRange: nil)
            draw(number, line.minY, line.height)
            position = NSMaxRange(range)
            number += 1
        }
        if position >= string.length, layout.extraLineFragmentTextContainer != nil {
            draw(number, layout.extraLineFragmentRect.minY, layout.extraLineFragmentRect.height)
        } else if string.length == 0 { draw(1, 0, 15) }
    }
}

/// 편집기와 대화의 코드에 함께 쓰는 구문 색상(CodeHTML.tokens의 종류 순서)
enum CodeColors {
    static func color(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }
    static let tokens = [color(0x77808A, 0x838B95), color(0x0B6E4F, 0x8FD3A5), color(0xA8480B, 0xEEB07A), color(0x8A35B5, 0xCF9CF0)]
}
