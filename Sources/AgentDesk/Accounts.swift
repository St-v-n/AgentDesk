import SwiftUI

/// 연동하는 서비스. 비밀번호와 토큰은 앱이 받거나 저장하지 않고 각 공식 CLI에 맡긴다.
enum Account: String, CaseIterable, Identifiable {
    case claude, codex, github
    var id: String { rawValue }

    init(_ agent: AgentKind) { self = agent == .claude ? .claude : .codex }
    var agent: AgentKind? { AgentKind(rawValue: rawValue) }
    var name: String { agent?.name ?? "GitHub" }
    var icon: String { agent?.icon ?? "arrow.triangle.pull" }
    var tint: Color { agent?.tint ?? .primary }
    var tool: String { agent?.executable ?? "gh" }
    var purpose: String {
        switch self {
        case .claude: "Claude 구독이나 Console 계정으로 대화합니다."
        case .codex: "ChatGPT 계정으로 대화합니다."
        case .github: "푸시, PR 만들기, 저장소 가져오기에 씁니다."
        }
    }
    var installCommand: String { agent?.installHint ?? "brew install gh" }
    var logins: [(label: String, command: String)] {
        switch self {
        case .claude: [("Claude 구독으로 로그인", "claude auth login"), ("Console 계정으로 로그인 (API 요금)", "claude auth login --console")]
        case .codex: [("ChatGPT로 로그인", "codex login"), ("기기 코드로 로그인", "codex login --device-auth")]
        case .github: [("GitHub로 로그인", "gh auth login --hostname github.com --git-protocol https --web")]
        }
    }
    func logoutCommand(_ user: String?) -> String {
        switch self {
        case .claude: "claude auth logout"
        case .codex: "codex logout"
        case .github: "gh auth logout --hostname github.com" + (user.map { " --user '\($0.replacingOccurrences(of: "'", with: ""))'" } ?? "")
        }
    }

    enum Status: Equatable {
        case notInstalled, loggedOut
        case loggedIn(user: String?, detail: String)
        case unknown(String)
        var isLoggedIn: Bool { if case .loggedIn = self { true } else { false } }
    }

    private var statusArguments: [String] {
        switch self {
        case .claude: ["auth", "status", "--json"]
        case .codex: ["login", "status"]
        case .github: ["auth", "status", "--hostname", "github.com", "--json", "hosts"]
        }
    }

    func status() -> Status {
        guard let path = ShellEnvironment.find(tool) else { return .notInstalled }
        // codex는 상태를 stderr로 내보낸다. JSON을 주는 쪽은 경고가 섞이지 않게 stdout만 읽는다.
        let command = "exec \"$0\" \"$@\"" + (self == .codex ? " 2>&1" : "")
        let result = ShellEnvironment.run("/bin/sh", ["-c", command, path] + statusArguments, environment: ShellEnvironment.environment, timeout: 20)
        return Self.parse(self, result.output, code: result.status)
    }

    static func parse(_ account: Account, _ output: String, code: Int32) -> Status {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        switch account {
        case .claude:
            guard let json = parseJSON(text), let loggedIn = json["loggedIn"] as? Bool else { return .unknown(text.isEmpty ? "상태를 확인하지 못했습니다 (코드 \(code))." : String(text.prefix(200))) }
            guard loggedIn else { return .loggedOut }
            let plan = (json["subscriptionType"] as? String).map { "\($0.capitalized) 구독" }
            return .loggedIn(user: json["email"] as? String, detail: plan ?? json["authMethod"] as? String ?? "")
        case .codex:
            if text.localizedCaseInsensitiveContains("not logged in") { return .loggedOut }
            guard code == 0 else { return .unknown(text.isEmpty ? "상태를 확인하지 못했습니다 (코드 \(code))." : String(text.prefix(200))) }
            // API 키로 로그인했으면 키 일부가 함께 나오므로 그 앞까지만 쓴다.
            let line = text.components(separatedBy: "\n").last { $0.localizedCaseInsensitiveContains("logged in") } ?? ""
            return .loggedIn(user: nil, detail: line.components(separatedBy: " - ")[0])
        case .github:
            guard let hosts = parseJSON(text)?["hosts"] as? [String: Any] else {
                return .unknown(text.isEmpty ? "상태를 확인하지 못했습니다. gh가 오래됐다면 brew upgrade gh로 업데이트해 주세요." : String(text.prefix(200)))
            }
            guard let user = (hosts["github.com"] as? [[String: Any]])?.first(where: { $0["active"] as? Bool == true }) else { return .loggedOut }
            guard user["state"] as? String == "success" else { return .unknown("로그인이 만료되었거나 GitHub에 연결할 수 없습니다. 다시 로그인해 주세요.") }
            return .loggedIn(user: user["login"] as? String, detail: "github.com")
        }
    }
}

@MainActor
final class Accounts: ObservableObject {
    static let shared = Accounts()
    @Published private(set) var status: [Account: Account.Status] = [:]
    @Published private(set) var checking: Set<Account> = []
    /// 로그인 상태를 바꾼 뒤 불린다. 실행 중이던 에이전트가 새 계정으로 다시 시작하게 한다.
    var onChange: ((Account) -> Void)?

    func refresh(_ accounts: [Account] = Account.allCases) {
        for account in accounts where checking.insert(account).inserted {
            Task {
                let result = await Task.detached { account.status() }.value
                status[account] = result
                checking.remove(account)
            }
        }
    }
    func finished(_ account: Account) {
        refresh([account])
        onChange?(account)
    }
}

/// 새 세션에 쓰는 기본값
enum Preferences {
    static var defaults: UserDefaults { .standard }
    static var agent: AgentKind { defaults.string(forKey: "defaultAgent").flatMap(AgentKind.init) ?? .claude }
    static var notifies: Bool { defaults.object(forKey: "notifies") as? Bool ?? true }
    static func modelKey(_ agent: AgentKind) -> String { "defaultModel.\(agent.rawValue)" }
    static func modeKey(_ agent: AgentKind) -> String { "defaultMode.\(agent.rawValue)" }
    static func model(_ agent: AgentKind) -> String { defaults.string(forKey: modelKey(agent)) ?? "" }
    static func mode(_ agent: AgentKind) -> String {
        let saved = defaults.string(forKey: modeKey(agent))
        return agent.modes.first { $0.id == saved }?.id ?? agent.modes[0].id
    }
}
