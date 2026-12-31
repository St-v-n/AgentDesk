import Foundation

/// 파일과 diff를 줄 번호·구문 강조가 있는 HTML로 만든다. 스크립트는 넣지 않는다.
enum CodeHTML {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static let keywords = """
    abstract and as async await bool boolean break case catch char class const continue def default defer del delete do \
    double elif else enum export extends extension extern false final finally float fn for from func function global go \
    guard if impl implements import in init inout int interface internal is lambda let long loop match mod module mut \
    namespace new nil none None not null number object of or override package pass private protocol pub public raise \
    readonly ref return self Self static string struct super switch template this throw throws trait true True False try \
    type typealias typeof undefined union unsafe use using var virtual void where while with yield fi then done esac echo local
    """.split(separator: " ").joined(separator: "|")

    private static let cStyle: Set<String> = ["swift", "js", "jsx", "ts", "tsx", "mjs", "cjs", "java", "kt", "kts", "c", "h", "cc",
        "cpp", "hpp", "m", "mm", "cs", "go", "rs", "php", "scala", "dart", "css", "scss", "less", "json", "jsonc", "vue", "svelte", "gradle", "proto"]
    private static let hashStyle: Set<String> = ["py", "rb", "sh", "bash", "zsh", "yml", "yaml", "toml", "ini", "conf", "pl", "r",
        "dockerfile", "makefile", "mk", "env", "gitignore", "tf", "ex", "exs"]
    private static let markup: Set<String> = ["html", "htm", "xml", "svg", "plist", "xhtml"]
    private static var cache: [String: NSRegularExpression] = [:]

    private static func regex(for language: String) -> NSRegularExpression? {
        let family = cStyle.contains(language) ? "c" : hashStyle.contains(language) ? "hash"
            : markup.contains(language) ? "markup" : language == "sql" || language == "lua" ? "dash" : ""
        guard !family.isEmpty else { return nil }
        if let cached = cache[family] { return cached }
        let strings = #""(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#
        let pattern: String
        if family == "markup" {
            pattern = #"(<!--[\s\S]*?-->)|("[^"\n]*"|'[^'\n]*')|(\b\d+\b)|(</?[A-Za-z][\w:-]*|/?>)"#
        } else {
            let comment = family == "c" ? #"/\*[\s\S]*?\*/|(?<!:)//[^\n]*"# : family == "hash" ? #"(?<![\w$&{])#[^\n]*"# : #"--[^\n]*"#
            let long = family == "c" ? #"`(?:\\.|[^`\\])*`|"# : family == "hash" ? #""""[\s\S]*?"""|'''[\s\S]*?'''|"# : ""
            pattern = "(\(comment))|(\(long)\(strings))|(\\b(?:0x[0-9A-Fa-f]+|\\d[\\d_]*(?:\\.\\d+)?)\\b)|(\\b(?:\(keywords))\\b)"
        }
        let result = try? NSRegularExpression(pattern: pattern)
        cache[family] = result
        return result
    }

    static func language(of path: String) -> String {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? name.trimmingCharacters(in: ["."]) : ext
    }

    /// 답변의 코드 블록에 적힌 언어 이름을 확장자로 바꾼다.
    static func language(named name: String) -> String {
        let name = name.lowercased().prefix { !$0.isWhitespace && $0 != "{" && $0 != ":" }
        return ["javascript": "js", "typescript": "ts", "python": "py", "python3": "py", "shell": "sh", "console": "sh", "ruby": "rb", "rust": "rs",
                "golang": "go", "kotlin": "kt", "c++": "cpp", "csharp": "cs", "c#": "cs", "objc": "m", "objective-c": "m", "docker": "dockerfile"][name] ?? String(name)
    }

    /// 구문 강조할 범위와 종류(1 주석, 2 문자열, 3 숫자, 4 키워드)
    static func tokens(_ text: String, language: String) -> [(range: NSRange, kind: Int)] {
        guard text.utf16.count < 400_000, let regex = regex(for: language) else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).compactMap { match in
            (1...4).first { match.range(at: $0).location != NSNotFound }.map { (match.range, $0) }
        }
    }

    /// 여러 줄에 걸친 토큰은 줄마다 span을 닫았다 다시 연다.
    static func highlight(_ text: String, language: String) -> String {
        let ns = text as NSString
        var html = "", position = 0
        for (range, kind) in tokens(text, language: language) {
            html += escape(ns.substring(with: NSRange(location: position, length: range.location - position)))
            let open = "<span class=t\(kind)>"
            html += open + escape(ns.substring(with: range)).replacingOccurrences(of: "\n", with: "</span>\n" + open) + "</span>"
            position = range.location + range.length
        }
        return html + escape(ns.substring(from: position))
    }

    struct DiffLine: Equatable {
        enum Kind: Equatable { case hunk, context, added, removed }
        var kind: Kind
        var old: Int?
        var new: Int?
        var text: String
    }

    static func parseDiff(_ patch: String) -> [DiffLine] {
        var result: [DiffLine] = []
        var old = 0, new = 0, oldLeft = 0, newLeft = 0
        for line in patch.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if oldLeft <= 0, newLeft <= 0 {
                guard let m = line.firstMatch(of: /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$/) else { continue }
                old = Int(m.1)!; new = Int(m.3)!
                oldLeft = m.2.flatMap { Int($0) } ?? 1
                newLeft = m.4.flatMap { Int($0) } ?? 1
                result.append(DiffLine(kind: .hunk, text: String(m.5).trimmingCharacters(in: .whitespaces)))
                continue
            }
            let text = String(line.dropFirst())
            switch line.first {
            case "+": result.append(DiffLine(kind: .added, new: new, text: text)); new += 1; newLeft -= 1
            case "-": result.append(DiffLine(kind: .removed, old: old, text: text)); old += 1; oldLeft -= 1
            case "\\": continue
            default:
                result.append(DiffLine(kind: .context, old: old, new: new, text: text))
                old += 1; new += 1; oldLeft -= 1; newLeft -= 1
            }
        }
        return result
    }

    /// 줄 번호를 누르면 이 주소로 이동하려 하고, CodeWebView가 가로채 코멘트 입력을 연다.
    static let commentScheme = "agentdesk-comment"
    static func commentTarget(_ url: URL) -> (removed: Bool, line: Int)? {
        guard url.scheme == commentScheme, let m = url.absoluteString.wholeMatch(of: /[a-z-]+:([on])(\d+)/), let line = Int(m.2) else { return nil }
        return (m.1 == "o", line)
    }

    static func diff(_ patch: String, path: String, comments: [LineComment] = []) -> String {
        let lines = parseDiff(patch)
        guard !lines.isEmpty else {
            return page("<p class=empty>\(patch.contains("Binary files") ? "바이너리 파일이라 내용을 비교할 수 없습니다." : "표시할 내용 변경이 없습니다.")</p>")
        }
        let language = language(of: path)
        let rows = lines.map { line -> String in
            if line.kind == .hunk { return "<tr class=hunk><td class=n><td class=n><td class=c>\(escape(line.text)) \n" }
            let (css, mark) = line.kind == .added ? ("add", "+") : line.kind == .removed ? ("del", "-") : ("", " ")
            let removed = line.kind == .removed
            func number(_ n: Int?, link: Bool) -> String {
                guard let n else { return "<td class=n>" }
                return link ? "<td class=n><a data-n=\(n) title='이 줄에 코멘트' href='\(commentScheme):\(removed ? "o" : "n")\(n)'></a>" : "<td class=n data-n=\(n)>"
            }
            let notes = comments.filter { $0.path == path && $0.removed == removed && $0.line == (removed ? line.old : line.new) }
                .map { "<tr class=note><td class=n><td class=n><td class=c>\(escape($0.text))\n" }.joined()
            return "<tr class='\(css)'>\(number(line.old, link: removed))\(number(line.new, link: !removed))<td class=c data-m='\(mark)'>\(highlight(line.text, language: language))\n" + notes
        }
        return page("<table class=diff>" + rows.joined() + "</table>")
    }

    private static func page(_ body: String) -> String {
        """
        <!doctype html><meta charset=utf-8>
        <meta http-equiv=Content-Security-Policy content="default-src 'none'; style-src 'unsafe-inline'">
        <style>
        :root{color-scheme:light dark;--bg:#fff;--fg:#24292f;--n:#a0a6ad;--add:#e2f6e7;--del:#fdeaea;--hunk:#f0f3f7;
        --t1:#77808a;--t2:#0b6e4f;--t3:#a8480b;--t4:#8a35b5;--mark:#fff4c2}
        @media(prefers-color-scheme:dark){:root{--bg:#1e1e1e;--fg:#d9dce1;--n:#646a73;--add:#17351f;--del:#411f22;--hunk:#282b31;
        --t1:#838b95;--t2:#8fd3a5;--t3:#eeb07a;--t4:#cf9cf0;--mark:#4b431c}}
        body{margin:0;background:var(--bg);color:var(--fg);font:\(Preferences.codeFont)px/1.6 ui-monospace,Menlo,monospace}
        table{border-spacing:0;min-width:100%;padding:6px 0}td{padding:0;vertical-align:top}
        .n{width:1%;min-width:30px;padding:0 10px 0 8px;text-align:right;color:var(--n);user-select:none;-webkit-user-select:none}
        .n::before,.n a::before{content:attr(data-n)}.n a{color:inherit;text-decoration:none;display:block;cursor:pointer}
        tr:hover .n a::before{content:"+ " attr(data-n);color:#3b82f6;font-weight:bold}
        .note td{background:var(--hunk)}.diff .note .c{white-space:pre-wrap;font-family:-apple-system;padding:5px 24px 5px 0}.diff .note .c::before{content:"💬";width:22px}
        .c{white-space:pre;padding-right:24px;tab-size:4}
        .diff .c::before{content:attr(data-m);display:inline-block;width:16px;color:var(--n)}
        .add{background:var(--add)}.del{background:var(--del)}.hunk td{background:var(--hunk);color:var(--n);padding-top:2px;padding-bottom:2px}
        .t1{color:var(--t1)}.t2{color:var(--t2)}.t3{color:var(--t3)}.t4{color:var(--t4)}
        .focus{background:var(--mark)}.empty{padding:24px;color:var(--n);font:13px -apple-system}
        </style>\(body)
        """
    }
}
