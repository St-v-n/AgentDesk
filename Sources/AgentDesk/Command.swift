import Foundation

/// 입력창에서 앱이 직접 처리하는 명령. 나머지는 모두 현재 에이전트에게 전달한다.
enum Command: Equatable {
    case agent(AgentKind, prompt: String?)
    case agentList
    case model(String?)
    case cd(String)
    case shell(String)
    case newChat
    case help
    case prompt(String)

    static let suggestions: [(command: String, hint: String)] =
        AgentKind.allCases.map { ("/\($0.executable)", "\($0.name)로 전환") } + [
            ("/model ", "모델 변경"), ("/cd ", "프로젝트 폴더 이동"), ("/new", "새 세션"), ("/help", "명령 보기"),
        ]

    static func parse(_ text: String) -> Command {
        let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard let head = parts.first else { return .prompt(text) }
        let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""

        if text.hasPrefix("!") {
            let command = text.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            return command.isEmpty ? .help : .shell(command)
        }
        let slash = head.hasPrefix("/")
        if let kind = AgentKind(rawValue: slash ? String(head.dropFirst()) : head) {
            if rest.isEmpty { return .agent(kind, prompt: nil) }
            if slash { return .agent(kind, prompt: rest) }
            // `codex "…"`는 셸처럼 받되, "codex 랑 비교해줘" 같은 문장은 그대로 전달한다.
            if rest.count > 2, let quote = rest.first, "\"'".contains(quote), rest.last == quote {
                return .agent(kind, prompt: String(rest.dropFirst().dropLast()))
            }
            return .prompt(text)
        }
        switch head {
        case "/agent": return AgentKind(rawValue: rest.lowercased()).map { .agent($0, prompt: nil) } ?? .agentList
        case "/model": return .model(rest.isEmpty ? nil : rest)
        case "/cd": return .cd(rest)
        case "cd" where !text.contains("\n") && (rest.isEmpty || rest.hasPrefix("/") || rest.hasPrefix("~") || rest.hasPrefix(".") || !rest.contains(" ")):
            return .cd(rest)
        case "/new", "/clear": return .newChat
        case "/help": return .help
        default: return .prompt(text)
        }
    }

    static func directory(_ input: String, from folder: URL) -> URL? {
        var path = input
        if path.count > 1, let quote = path.first, "\"'".contains(quote), path.last == quote { path = String(path.dropFirst().dropLast()) }
        path = path.replacingOccurrences(of: "\\ ", with: " ")
        let target = path.isEmpty ? NSHomeDirectory() : Session.normalize(path, in: folder)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: target, isDirectory: &isDirectory) && isDirectory.boolValue
            ? URL(fileURLWithPath: target) : nil
    }

    static var helpText: String { """
    claude · codex — 에이전트 전환 (대화는 이어집니다)
    codex "할 일" — 전환하면서 바로 요청
    /model 이름 — 모델 변경
    cd 경로 — 프로젝트 폴더 이동 (!cd 경로도 같습니다)
    !명령 — 셸 명령 직접 실행 (예: !git status)
    /new — 새 세션
    작업 중에도 추가로 지시할 수 있습니다 · 파일과 이미지는 붙여넣거나 끌어다 놓으세요
    ↑ ↓ 이전 입력 · Tab 명령 완성 · Esc 중단 · \(Preferences.sendsWithCommand ? "⌘Return 보내기" : "Shift+Return 줄바꿈")
    그 밖의 /명령은 에이전트에게 그대로 전달됩니다.
    """ }
}

/// 다른 에이전트가 한 일과 셸 실행 결과를, 아직 보지 못한 에이전트에게 글로 넘겨준다.
enum Handoff {
    static func prompt(_ text: String, unseen: [ChatItem], notes: [String] = [], limit: Int = 24_000) -> String {
        var entries: [String] = []
        for item in unseen {
            switch item.kind {
            case .user: entries.append("[사용자] \(item.text)" + (item.attachments ?? []).map { "\n(첨부: \($0))" }.joined())
            case .assistant: entries.append("[\(item.agent?.name ?? "이전 에이전트")] \(item.text)")
            case .tool:
                guard let tool = item.tool else { continue }
                var line = "[도구 \(tool.name)] \(tool.title.prefix(500))"
                if tool.name == ToolCall.shellName { line += "\n" + tool.output.suffix(3000) }
                entries.append(line)
            case .notice, .error: continue
            }
        }
        let notice = notes.isEmpty ? "" : "<app_notes>\n지난 답변 이후 사용자가 앱에서 직접 한 일입니다. 해당 파일은 다시 읽고 작업하세요.\n"
            + notes.map { "- \($0)" }.joined(separator: "\n") + "\n</app_notes>\n\n"
        guard !entries.isEmpty else { return notice + text }
        var kept: [String] = [], size = 0
        for entry in entries.reversed() {
            let entry = entry.count > 6000 ? String(entry.prefix(6000)) + "…" : entry
            size += entry.count
            if size > limit { kept.append("(앞부분 생략)"); break }
            kept.append(entry)
        }
        return """
        <previous_conversation>
        같은 대화에서 다른 에이전트가 진행했거나 사용자가 셸에서 실행한 내용입니다. 맥락으로만 참고하세요.

        \(kept.reversed().joined(separator: "\n\n"))
        </previous_conversation>

        \(notice)\(text)
        """
    }
}
