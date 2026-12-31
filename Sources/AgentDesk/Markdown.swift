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
            text[run.range].font = .system(size: 12, design: .monospaced)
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
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(MarkdownBlock.parse(text).enumerated()), id: \.offset) { _, block in view(for: block) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inline(text)
        case .heading(let level, let text):
            inline(text).font(.system(size: level == 1 ? 16 : level == 2 ? 14.5 : 13, weight: .bold, design: .monospaced)).padding(.top, 5)
        case .item(let indent, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit()
                inline(text)
            }.padding(.leading, CGFloat(indent) * 16 + 4)
        case .quote(let text):
            inline(text).foregroundStyle(.secondary).padding(.leading, 12)
                .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 3) }
        case .code(let language, let text):
            CodeBlock(language: language, text: text)
        case .table(let rows):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 7) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                inline(cell).fontWeight(index == 0 ? .semibold : .regular).frame(maxWidth: 280, alignment: .leading)
                            }
                        }
                        if index == 0 { Divider() }
                    }
                }.padding(.vertical, 4)
            }
        case .rule:
            Divider()
        }
    }

    private func inline(_ text: String) -> some View {
        Text(InlineMarkdown.render(text)).lineSpacing(3.5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

struct CodeBlock: View {
    let language: String
    let text: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "코드" : language).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "복사됨" : "복사") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 12).padding(.vertical, 6)
            Divider().opacity(0.5)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text).font(.system(size: 12, design: .monospaced)).lineSpacing(3).textSelection(.enabled).padding(12)
            }
        }
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
    }
}
