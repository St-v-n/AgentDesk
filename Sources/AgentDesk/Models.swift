import Foundation
import SwiftUI

struct Choice: Identifiable, Hashable {
    let id: String
    let label: String
    let hint: String
}

/// 새 에이전트를 추가하려면 여기에 case를 더하고 `AgentBackend` 구현을 연결하면 된다.
enum AgentKind: String, Codable, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }

    var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }
    var executable: String { rawValue }
    var icon: String {
        switch self {
        case .claude: "sparkle"
        case .codex: "chevron.left.forwardslash.chevron.right"
        }
    }
    var tint: Color {
        switch self {
        case .claude: Color(red: 0.84, green: 0.45, blue: 0.30)
        case .codex: Color(red: 0.10, green: 0.60, blue: 0.52)
        }
    }
    var installHint: String {
        switch self {
        case .claude: "curl -fsSL https://claude.ai/install.sh | bash"
        case .codex: "brew install --cask codex"
        }
    }
    var isInstalled: Bool { ShellEnvironment.find(executable) != nil }
    var models: [Choice] { builtInModels + Preferences.extraModels(self).map { Choice(id: $0, label: $0, hint: "") } }
    /// 답변에 들이는 노력. 빈 값이면 CLI 설정을 따른다.
    var efforts: [String] { self == .claude ? ["low", "medium", "high", "xhigh", "max"] : ["low", "medium", "high"] }
    var builtInModels: [Choice] {
        switch self {
        case .claude: [
            Choice(id: "", label: "기본 모델", hint: "Claude Code 설정을 따름"),
            Choice(id: "opus", label: "Opus", hint: ""),
            Choice(id: "sonnet", label: "Sonnet", hint: ""),
            Choice(id: "haiku", label: "Haiku", hint: ""),
        ]
        case .codex: [Choice(id: "", label: "기본 모델", hint: "Codex 설정을 따름")]
        }
    }
    var modes: [Choice] {
        switch self {
        case .claude: [
            Choice(id: "manual", label: "확인 후 실행", hint: "수정·명령 실행 전에 물어봅니다"),
            Choice(id: "acceptEdits", label: "수정 자동 승인", hint: "파일 수정은 바로, 명령은 물어봅니다"),
            Choice(id: "plan", label: "계획만", hint: "수정하지 않고 계획을 세웁니다"),
        ]
        case .codex: [
            Choice(id: "read-only", label: "읽기 전용", hint: "파일을 수정하지 않습니다"),
            Choice(id: "workspace-write", label: "수정 허용", hint: "폴더 안에서는 묻지 않고 수정합니다"),
        ]
        }
    }
    func makeBackend(directory: URL, resumeID: String?) -> AgentBackend {
        switch self {
        case .claude: ClaudeBackend(directory: directory, resumeID: resumeID)
        case .codex: CodexBackend(directory: directory, resumeID: resumeID)
        }
    }
}

struct ToolCall: Codable, Equatable {
    enum Status: String, Codable { case running, done, failed }
    /// 사용자가 `!`로 직접 실행한 명령
    static let shellName = "Shell"
    var id: String
    var name: String
    var title: String
    var detail: String
    var output = ""
    var status = Status.running
    var filePath: String?
}

struct ChatItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case user, assistant, tool, notice, error }
    var id = UUID()
    var kind: Kind
    var text = ""
    var tool: ToolCall?
    var agent: AgentKind?
    var attachments: [String]?
    /// 작업 중에 보내 아직 에이전트가 읽지 않은 지시
    var pending: Bool?
    /// 이 요청을 시작하기 직전의 파일 상태와 그 폴더
    var tree: String?
    var treeFolder: String?
}

/// 대화가 차지하는 컨텍스트와 지금까지의 사용량
struct Usage: Codable, Equatable {
    var context = 0
    var window: Int?
    var cost = 0.0
    var fraction: Double? { window.map { Double(context) / Double(max($0, 1)) } }
}

/// 계정 단위의 사용 한도. 모든 세션이 함께 쓴다.
@MainActor
final class UsageLimits: ObservableObject {
    struct Window: Equatable { var name: String; var utilization: Double; var resetsAt: Date? }
    static let shared = UsageLimits()
    @Published var windows: [Window] = []
}

/// 변경 내용의 한 줄에 남긴 말. 다음 요청에 함께 보낸다.
struct LineComment: Identifiable, Equatable {
    var id = UUID()
    var path: String
    var line: Int
    /// 삭제된 줄이면 이전 파일의 줄 번호다.
    var removed: Bool
    var code: String
    var text = ""

    var place: String { removed ? "\(path) 삭제된 \(line)행" : "\(path):\(line)" }
    static func prompt(_ comments: [LineComment], _ text: String) -> String {
        (comments.map { "\($0.place)  `\($0.code.trimmingCharacters(in: .whitespaces).prefix(160))`\n→ \($0.text)" } + (text.isEmpty ? [] : [text])).joined(separator: "\n\n")
    }
}

struct AgentMessage {
    var id = UUID()
    var text: String
    var images: [URL] = []
}

struct Question: Equatable, Identifiable {
    struct Option: Equatable { var label: String; var description: String }
    var text: String
    var header: String
    var multiSelect: Bool
    var options: [Option]
    var id: String { text }
}

struct ApprovalRequest: Identifiable {
    var id: String
    var toolName: String
    var title: String
    var detail: String
    var plan: String?
    var questions: [Question] = []
    var input: [String: Any] = [:]
    var suggestions: [[String: Any]] = []
}

enum ApprovalDecision {
    case allow
    case allowForSession
    case deny
    case answers([String: String])
}

enum AgentEvent {
    case sessionID(String)
    case mode(String)
    case textStart
    case textDelta(String)
    case text(String)
    case toolStart(ToolCall)
    case toolEnd(id: String, output: String, failed: Bool)
    case approval(ApprovalRequest)
    case approvalCancelled(String)
    case notice(String)
    /// error가 nil이면 정상 종료
    case turnEnd(error: String?)
    /// 지금 컨텍스트에 들어 있는 토큰
    case context(Int)
    /// 대화가 요약돼 앞서 전달한 지침이 사라졌을 수 있다
    case compacted
    case usage(window: Int?, cost: Double)
    case limits([UsageLimits.Window])
    /// 작업 중에 보낸 지시를 에이전트가 읽었다
    case delivered(UUID)
}

/// 모든 메서드와 콜백은 메인 스레드에서 호출된다.
protocol AgentBackend: AnyObject {
    var onEvent: ((AgentEvent) -> Void)? { get set }
    func send(_ message: AgentMessage, model: String, mode: String)
    /// 멈추지 않고 지시를 끼워 넣는다. 지원하지 않으면 false.
    func steer(_ message: AgentMessage) -> Bool
    func respond(to request: ApprovalRequest, _ decision: ApprovalDecision)
    func interrupt()
    func stop()
}
