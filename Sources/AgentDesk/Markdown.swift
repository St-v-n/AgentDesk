import SwiftUI

enum LinkFinder {
    // ASCII만 허용해 "http://localhost:3000에서"처럼 조사가 붙어도 주소만 잡는다.
    private static let regex = try! NSRegularExpression(pattern: #"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#)

    static func ranges(in text: String) -> [(Range<String.Index>, URL)] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard var range = Range(match.range, in: text) else { return nil }
            while let last = text[range].last {
                let unbalanced = last == ")" && text[range].filter { $0 == ")" }.count > text[range].filter { $0 == "(" }.count
                guard ".,;:!?'*_]".contains(last) || unbalanced else { break }
                range = range.lowerBound..<text.index(before: range.upperBound)
            }
            guard let url = URL(string: String(text[range])), url.host != nil else { return nil }
            return (range, url)
        }
    }

    static func urls(in texts: [String]) -> [URL] {
        var seen = Set<URL>()
        return texts.flatMap { ranges(in: $0).map(\.1) }.filter { seen.insert($0).inserted }
    }

    static func looksLikePath(_ text: String) -> Bool {
        text.range(of: #"^[~./\p{L}\p{N}_@+\-\[\]()]+\.[A-Za-z][A-Za-z0-9]{0,9}(:\d+)?(-\d+)?$"#, options: .regularExpression) != nil
            && !text.contains("..") && !text.hasSuffix("()")
    }
}

extension AttributedString {
    /// 셸 출력처럼 서식 없는 글에서 주소만 링크로 만든다.
    init(linking plain: String) {
        self.init(plain)
        for (range, url) in LinkFinder.ranges(in: plain) {
            let start = characters.index(startIndex, offsetBy: plain.distance(from: plain.startIndex, to: range.lowerBound))
            self[start..<characters.index(start, offsetBy: plain.distance(from: range.lowerBound, to: range.upperBound))].link = url
        }
    }
}

enum MarkdownBlock: Equatable {
    case paragraph(String)
    case heading(Int, String)
    case item(indent: Int, marker: String, text: String)
    case quote(String)
    case code(language: String, text: String)
    case table([[String]])
    case rule

    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix { $0 == trimmed.first })
                let language = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    body.append(lines[i]); i += 1
                }
                blocks.append(.code(language: language, text: body.joined(separator: "\n")))
            } else if trimmed.isEmpty {
                flush()
            } else if let m = trimmed.firstMatch(of: /^(#{1,6})\s+(.+)$/) {
                flush(); blocks.append(.heading(m.1.count, String(m.2)))
            } else if trimmed.wholeMatch(of: /(-{3,}|\*{3,}|_{3,})/) != nil {
                flush(); blocks.append(.rule)
            } else if let m = line.firstMatch(of: /^(\s*)([-*+]|\d+[.)])\s+(.*)$/) {
                flush()
                let marker = m.2.count == 1 ? "•" : String(m.2)
                var text = String(m.3)
                while i + 1 < lines.count, lines[i + 1].hasPrefix("  "),
                      lines[i + 1].firstMatch(of: /^\s*([-*+]|\d+[.)]|```|\|)/) == nil,
                      !lines[i + 1].trimmingCharacters(in: .whitespaces).isEmpty {
                    i += 1; text += "\n" + lines[i].trimmingCharacters(in: .whitespaces)
                }
                blocks.append(.item(indent: m.1.count / 2, marker: marker, text: text))
            } else if trimmed.hasPrefix(">") {
                flush()
                var body = [trimmed]
                while i + 1 < lines.count, lines[i + 1].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    i += 1; body.append(lines[i].trimmingCharacters(in: .whitespaces))
                }
                blocks.append(.quote(body.map { $0.dropFirst().trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")))
            } else if trimmed.hasPrefix("|"), i + 1 < lines.count,
                      lines[i + 1].trimmingCharacters(in: .whitespaces).wholeMatch(of: /\|?[\s:|-]*-[\s:|-]*/) != nil {
                flush()
                var rows = [cells(trimmed)]
                i += 1
                while i + 1 < lines.count, lines[i + 1].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    i += 1; rows.append(cells(lines[i].trimmingCharacters(in: .whitespaces)))
                }
                let width = rows[0].count
                blocks.append(.table(rows.map { Array(($0 + Array(repeating: "", count: width)).prefix(width)) }))
            } else {
                paragraph.append(line)
            }
            i += 1
        }
        flush()
        return blocks
    }

    private static func cells(_ line: String) -> [String] {
        var body = line
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        return body.replacingOccurrences(of: "\\|", with: "\u{1}").components(separatedBy: "|")
            .map { $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces) }
    }
}

enum InlineMarkdown {
    static func render(_ source: String) -> AttributedString {
        var text = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(source)
        for run in text.runs where run.inlinePresentationIntent?.contains(.code) == true {
            text[run.range].font = .chat(12)
            text[run.range].backgroundColor = Color.primary.opacity(0.08)
            let content = String(text[run.range].characters)
            if run.link == nil, LinkFinder.looksLikePath(content),
               let path = content.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                text[run.range].link = URL(string: "agentdesk-file:" + path)
            }
        }
        let plain = String(text.characters)
        for (range, url) in LinkFinder.ranges(in: plain) {
            let start = text.characters.index(text.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: range.lowerBound))
            let end = text.characters.index(start, offsetBy: plain.distance(from: range.lowerBound, to: range.upperBound))
            // 본문에 그대로 적힌 주소는 직접 찾은 범위를 우선한다. [글자](주소) 링크는 유지된다.
            text[start..<end].link = url
        }
        return text
    }
}

struct MarkdownView: View, Equatable {
    let text: String

    var body: some View {
        let blocks = MarkdownBlock.parse(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                view(for: block).padding(.top, index == 0 ? 0 : Self.gap(blocks[index - 1], block))
            }
        }
        .font(.prose(13.5)).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 제목 앞은 넓게, 제목 뒤와 목록 안은 좁게 띄워 묶음이 보이게 한다.
    static func gap(_ previous: MarkdownBlock, _ block: MarkdownBlock) -> CGFloat {
        if isHeading(block) { return 20 }
        if isHeading(previous) { return 7 }
        if case .item = previous, case .item = block { return 6 }
        return 12
    }
    /// 굵은 글씨 한 줄만 있는 문단은 소제목으로 쓴 것이다.
    static func isHeading(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .heading: true
        case .paragraph(let text): text.wholeMatch(of: /\*\*[^*\n]+\*\*:?/) != nil
        default: false
        }
    }

    @ViewBuilder private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inline(text).font(.prose(Self.isHeading(block) ? 14 : 13.5))
        case .heading(let level, let text):
            inline(text).font(.prose(level == 1 ? 18 : level == 2 ? 16 : 14, weight: .semibold))
        case .item(let indent, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 14, alignment: .trailing)
                inline(text)
            }.padding(.leading, CGFloat(indent) * 20)
        case .quote(let text):
            inline(text).foregroundStyle(.secondary).padding(.leading, 13)
                .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 3) }
        case .code(let language, let text):
            CodeBlock(language: language, text: text)
        case .table(let rows):
            table(rows)
        case .rule:
            Divider()
        }
    }

    private func table(_ rows: [[String]]) -> some View {
        TableLayout(columns: rows[0].count) {
            ForEach(rows.indices, id: \.self) { index in
                Rectangle().fill(Color.primary.opacity(index == 0 ? 0.06 : 0))
                    .overlay(alignment: .top) { if index > 0 { Rectangle().fill(Color.primary.opacity(0.09)).frame(height: 1) } }
            }
            ForEach(Array(rows.joined().enumerated()), id: \.offset) { index, cell in
                inline(cell).font(.prose(13, weight: index < rows[0].count ? .semibold : .regular)).padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
    }

    private func inline(_ text: String) -> some View {
        Text(InlineMarkdown.render(text)).lineSpacing(5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

/// 열 폭을 먼저 정한 뒤 그 폭으로 줄 높이를 재서, 긴 칸이 줄바꿈돼도 행이 겹치지 않는다.
/// 하위 뷰는 행 배경(행 수만큼) 다음에 칸이 행 순서대로 온다.
struct TableLayout: Layout {
    let columns: Int

    /// 좁은 열은 필요한 만큼 주고, 넓은 열끼리 남은 폭을 나눈다.
    static func widths(ideal: [CGFloat], available: CGFloat) -> [CGFloat] {
        guard ideal.reduce(0, +) > available else { return ideal }
        var result = ideal, left = available, open = ideal.count
        for index in ideal.indices.sorted(by: { ideal[$0] < ideal[$1] }) {
            result[index] = min(ideal[index], max(left / CGFloat(open), 0))
            left -= result[index]; open -= 1
        }
        return result
    }

    private func measure(_ subviews: Subviews, _ available: CGFloat) -> (widths: [CGFloat], heights: [CGFloat]) {
        let rows = subviews.count / (columns + 1)
        let ideal = (0..<columns).map { column in
            (0..<rows).map { subviews[rows + $0 * columns + column].sizeThatFits(.unspecified).width.rounded(.up) }.max() ?? 0
        }
        let widths = Self.widths(ideal: ideal, available: available)
        let heights = (0..<rows).map { row in
            (0..<columns).map { subviews[rows + row * columns + $0].sizeThatFits(.init(width: widths[$0], height: nil)).height.rounded(.up) }.max() ?? 0
        }
        return (widths, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = measure(subviews, proposal.width ?? .infinity)
        return CGSize(width: size.widths.reduce(0, +), height: size.heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (widths, heights) = measure(subviews, bounds.width)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            subviews[row].place(at: CGPoint(x: bounds.minX, y: y), proposal: .init(width: bounds.width, height: height))
            var x = bounds.minX
            for (column, width) in widths.enumerated() {
                subviews[heights.count + row * columns + column].place(at: CGPoint(x: x, y: y), proposal: .init(width: width, height: nil))
                x += width
            }
            y += height
        }
    }
}

struct CopyButton: View {
    let text: String
    let label: String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            Label(copied ? "복사됨" : label, systemImage: copied ? "checkmark" : "square.on.square").contentShape(Rectangle())
        }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
    }
}

struct CodeBlock: View {
    let language: String
    let text: String
    var title: String?
    /// 긴 줄을 옆으로 숨기지 않고 줄바꿈한다. 승인할 내용은 모두 보여야 한다.
    var wraps = false
    /// 정하면 줄바꿈하고, 넘치는 만큼 안에서 스크롤한다.
    var maxHeight: CGFloat?

    private func wrapped(_ code: some View) -> some View {
        code.fixedSize(horizontal: false, vertical: true).padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 색은 글자에만 입히므로 복사하면 원문 그대로다.
    static func colored(_ text: String, language: String) -> AttributedString {
        guard text.utf16.count < 30_000 else { return AttributedString(text) }
        let result = NSMutableAttributedString(string: text)
        let name = CodeHTML.language(named: language)
        if name == "diff" || name == "patch" {
            (text as NSString).enumerateSubstrings(in: NSRange(location: 0, length: result.length), options: .byLines) { line, range, _, _ in
                let color: NSColor? = line?.hasPrefix("+") == true ? .systemGreen : line?.hasPrefix("-") == true ? .systemRed : line?.hasPrefix("@@") == true ? .secondaryLabelColor : nil
                if let color { result.addAttribute(.foregroundColor, value: color, range: range) }
            }
        }
        for token in CodeHTML.tokens(text, language: name) {
            result.addAttribute(.foregroundColor, value: CodeColors.tokens[token.kind - 1], range: token.range)
        }
        return (try? AttributedString(result, including: \.appKit)) ?? AttributedString(text)
    }

    var body: some View {
        let code = Text(language.isEmpty ? AttributedString(linking: text) : Self.colored(text, language: language))
            .font(.chat(12)).lineSpacing(4).textSelection(.enabled)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title ?? (language.isEmpty ? "코드" : language)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                CopyButton(text: text, label: "복사")
            }.padding(.horizontal, 12).padding(.vertical, 7).background(Color.primary.opacity(0.04))
            if let maxHeight {
                ScrollView { wrapped(code) }.frame(maxHeight: maxHeight).fixedSize(horizontal: false, vertical: true)
            } else if wraps {
                wrapped(code)
            } else {
                ScrollView(.horizontal, showsIndicators: false) { code.padding(12) }
            }
        }
        .background(Color.primary.opacity(0.035)).clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
    }
}
