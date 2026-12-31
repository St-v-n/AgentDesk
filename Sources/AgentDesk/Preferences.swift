import SwiftUI

/// 설정 창에서 바꾸는 값. 화면은 같은 키를 @AppStorage로, 나머지 코드는 여기서 읽는다.
enum Preferences {
    nonisolated(unsafe) static var defaults = UserDefaults.standard

    enum Key {
        static let instructions = "instructions", usesInstructions = "usesInstructions"
        static let agent = "defaultAgent", folder = "startFolder", scope = "defaultScope", sendKey = "sendKey"
        static let notifies = "notifies", notifiesApproval = "notifiesApproval", sound = "notificationSound"
        static let theme = "theme", chatFont = "chatFontSize", codeFont = "codeFontSize", monospaced = "monospacedAnswers", wraps = "wrapsLines"
        static let homepage = "homepage", search = "searchEngine", worktrees = "worktreeFolder"
        static let allowed = "claudeAllowedTools", denied = "claudeDeniedTools"
        static func model(_ agent: AgentKind) -> String { "defaultModel.\(agent.rawValue)" }
        static func mode(_ agent: AgentKind) -> String { "defaultMode.\(agent.rawValue)" }
        static func models(_ agent: AgentKind) -> String { "extraModels.\(agent.rawValue)" }
        static func effort(_ agent: AgentKind) -> String { "effort.\(agent.rawValue)" }

        /// 공통 프롬프트는 직접 쓴 글이라 초기화 대상에서 뺀다.
        static var resettable: [String] {
            [agent, folder, scope, sendKey, notifies, notifiesApproval, sound, theme, chatFont, codeFont, monospaced, wraps, homepage, search, worktrees, allowed, denied]
                + AgentKind.allCases.flatMap { [model($0), mode($0), models($0), effort($0)] }
        }
    }

    private static func string(_ key: String) -> String { (defaults.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
    private static func lines(_ key: String) -> [String] {
        string(key).components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    private static func folder(_ key: String) -> URL? {
        let path = string(key)
        var isDirectory: ObjCBool = false
        return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue ? URL(fileURLWithPath: path) : nil
    }

    /// 모든 세션에 함께 전달할 지침. 꺼 두었으면 빈 문자열.
    static var instructions: String { bool(Key.usesInstructions, true) ? string(Key.instructions) : "" }

    static var agent: AgentKind { AgentKind(rawValue: string(Key.agent)) ?? .claude }
    static func model(_ agent: AgentKind) -> String { string(Key.model(agent)) }
    static func mode(_ agent: AgentKind) -> String {
        let saved = string(Key.mode(agent))
        return agent.modes.first { $0.id == saved }?.id ?? agent.modes[0].id
    }
    static func extraModels(_ agent: AgentKind) -> [String] { lines(Key.models(agent)) }
    static func effort(_ agent: AgentKind) -> String { string(Key.effort(agent)) }
    static var allowedTools: [String] { lines(Key.allowed) }
    static var deniedTools: [String] { lines(Key.denied) }

    static var startFolder: URL? { folder(Key.folder) }
    static var worktreeFolder: URL? { folder(Key.worktrees) }
    static var scope: ChangeScope { ChangeScope(rawValue: string(Key.scope)) ?? .session }
    static var sendsWithCommand: Bool { string(Key.sendKey) == "command" }

    static var notifies: Bool { bool(Key.notifies, true) }
    static var notifiesApproval: Bool { bool(Key.notifiesApproval, true) }
    static var notificationSound: Bool { bool(Key.sound, true) }

    static let defaultChatFont = 12.5, defaultCodeFont = 12.0
    static var chatFont: Double { size(Key.chatFont, defaultChatFont) }
    static var monospacedAnswers: Bool { bool(Key.monospaced, false) }
    static var codeFont: Double { size(Key.codeFont, defaultCodeFont) }
    private static func size(_ key: String, _ fallback: Double) -> Double {
        let value = defaults.double(forKey: key)
        return value > 0 ? min(max(value, 9), 28) : fallback
    }

    static var homepage: URL? { BrowserModel.url(from: string(Key.homepage)) }
    enum Search: String, CaseIterable {
        case google = "Google", naver = "네이버", duckduckgo = "DuckDuckGo", bing = "Bing"
        func url(_ text: String) -> URL? {
            let (base, name) = switch self {
            case .google: ("https://www.google.com/search", "q")
            case .naver: ("https://search.naver.com/search.naver", "query")
            case .duckduckgo: ("https://duckduckgo.com/", "q")
            case .bing: ("https://www.bing.com/search", "q")
            }
            var parts = URLComponents(string: base)!
            parts.queryItems = [URLQueryItem(name: name, value: text)]
            return parts.url
        }
    }
    static var search: Search { Search(rawValue: string(Key.search)) ?? .google }

    @MainActor static func applyTheme() {
        NSApp?.appearance = switch string(Key.theme) {
        case "light": NSAppearance(named: .aqua)
        case "dark": NSAppearance(named: .darkAqua)
        default: nil
        }
    }
}

/// 공통 프롬프트를 요청 앞에 붙인다. 이어 가는 세션은 처음 기록된 시스템 프롬프트를 계속 쓰므로,
/// 시스템 프롬프트 옵션으로는 바뀐 내용을 전할 수 없다.
enum Instructions {
    /// known: 이 에이전트의 세션이 마지막으로 받은 내용. 바뀐 것이 없으면 빈 문자열.
    static func preamble(_ current: String, known: String?) -> String {
        guard current != (known ?? "") else { return "" }
        if current.isEmpty { return "<user_instructions>\n앞서 전달한 공통 지침은 더 이상 적용하지 않습니다.\n</user_instructions>\n\n" }
        let replaces = (known ?? "").isEmpty ? "" : " 앞서 전달한 공통 지침을 대체합니다."
        return "<user_instructions>\n사용자가 모든 세션에 공통으로 지정한 지침입니다. 이 대화 내내 따르세요.\(replaces)\n\n\(current)\n</user_instructions>\n\n"
    }
}

extension Font {
    /// 설정한 대화 글자 크기에 맞춰 함께 커지고 작아진다.
    static func chat(_ size: Double, weight: Font.Weight = .regular) -> Font {
        .system(size: size * Preferences.chatFont / Preferences.defaultChatFont, weight: weight, design: .monospaced)
    }
    /// 대화 본문. 한글은 고정폭 글꼴에서 간격이 벌어져 기본은 시스템 글꼴을 쓴다.
    static func prose(_ size: Double, weight: Font.Weight = .regular) -> Font {
        Preferences.monospacedAnswers ? chat(size - 0.5, weight: weight)
            : .system(size: size * Preferences.chatFont / Preferences.defaultChatFont, weight: weight)
    }
}
