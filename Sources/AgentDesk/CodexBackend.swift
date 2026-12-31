import Foundation

/// `codex exec --json`은 턴마다 프로세스를 새로 띄우고 thread id로 이어 간다.
/// 비대화형이라 승인을 물을 수 없으므로 안전 범위는 샌드박스 모드로 정한다.
final class CodexBackend: AgentBackend {
    var onEvent: ((AgentEvent) -> Void)?
    private let directory: URL
    private var threadID: String?
    private var process: LineProcess?
    private var generation = 0
    private var interrupted = false
    private var lastError: String?
    private var started = Set<String>()
    var executableOverride: String?

    init(directory: URL, resumeID: String?) {
        self.directory = directory
        self.threadID = resumeID
    }

    static func arguments(model: String, mode: String, directory: String, threadID: String?, images: [URL] = []) -> [String] {
        var args = ["exec", "--json", "--skip-git-repo-check", "--sandbox", mode, "--cd", directory]
        if !model.isEmpty { args += ["--model", model] }
        let effort = Preferences.effort(.codex)
        if !effort.isEmpty { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
        if let threadID { args += ["resume", threadID] }
        return args + images.map { "--image=\($0.path)" } + ["-"]
    }

    func steer(_ message: AgentMessage) -> Bool { false }

    func send(_ message: AgentMessage, model: String, mode: String) {
        guard let path = executableOverride ?? ShellEnvironment.find("codex") else {
            onEvent?(.turnEnd(error: "codex 명령을 찾을 수 없습니다."))
            return
        }
        interrupted = false
        lastError = nil
        started = []
        generation += 1
        let current = generation
        do {
            let process = try LineProcess(
                executable: path,
                arguments: Self.arguments(model: model, mode: mode, directory: directory.path, threadID: threadID, images: message.images),
                directory: directory,
                onLine: { [weak self] line in
                    guard let self, self.generation == current else { return }
                    self.handle(line)
                },
                onExit: { [weak self] status, stderr in
                    guard let self, self.generation == current else { return }
                    self.process = nil
                    var message = self.lastError
                    if message == nil, status != 0 {
                        message = "Codex가 종료되었습니다 (코드 \(status)). \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
                    }
                    self.onEvent?(.turnEnd(error: self.interrupted ? nil : message))
                })
            self.process = process
            process.write(message.text)
            process.closeInput()
        } catch {
            onEvent?(.turnEnd(error: "Codex를 실행하지 못했습니다: \(error.localizedDescription)"))
        }
    }

    func respond(to request: ApprovalRequest, _ decision: ApprovalDecision) {}
    func interrupt() { interrupted = true; process?.interrupt() }
    func stop() { generation += 1; process?.terminate(); process = nil }

    func handle(_ line: String) {
        guard let json = parseJSON(line), let type = json["type"] as? String else { return }
        switch type {
        case "thread.started":
            if let id = json["thread_id"] as? String { threadID = id; onEvent?(.sessionID(id)) }
        case "turn.failed":
            lastError = (json["error"] as? [String: Any])?["message"] as? String ?? "요청을 완료하지 못했습니다."
        case "error":
            // 재연결 안내도 error로 오므로 실패로 단정하지 않고 알림으로만 보여 준다.
            if let message = json["message"] as? String { onEvent?(.notice(message)) }
        case "item.started", "item.completed":
            if let item = json["item"] as? [String: Any] { handle(item: item, completed: type == "item.completed") }
        default: break
        }
    }

    private func handle(item: [String: Any], completed: Bool) {
        let id = item["id"] as? String ?? UUID().uuidString
        let kind = item["type"] as? String ?? ""
        var call = ToolCall(id: id, name: "", title: "", detail: "")
        var output = ""
        switch kind {
        case "agent_message":
            if completed, let text = item["text"] as? String { onEvent?(.text(text)) }
            return
        case "error":
            if let message = item["message"] as? String { onEvent?(.notice(message)) }
            return
        case "command_execution":
            call.name = "Bash"
            call.title = item["command"] as? String ?? ""
            call.detail = call.title
            output = item["aggregated_output"] as? String ?? ""
        case "file_change":
            let changes = item["changes"] as? [[String: Any]] ?? []
            let paths = changes.compactMap { $0["path"] as? String }
            call.name = "Edit"
            call.title = paths.joined(separator: ", ")
            call.detail = changes.map { "\($0["kind"] as? String ?? "update")  \($0["path"] as? String ?? "")" }.joined(separator: "\n")
            call.filePath = paths.first
        case "mcp_tool_call":
            call.name = item["tool"] as? String ?? "MCP"
            call.title = item["server"] as? String ?? ""
        case "web_search":
            call.name = "WebSearch"
            call.title = item["query"] as? String ?? ""
        default: return
        }
        // Codex는 item id를 턴마다 item_0부터 다시 쓴다.
        call.id = "\(generation)-\(ObjectIdentifier(self).hashValue)-\(id)"
        if started.insert(id).inserted { onEvent?(.toolStart(call)) }
        if completed {
            let failed = item["status"] as? String == "failed" || (item["exit_code"] as? Int ?? 0) != 0
            onEvent?(.toolEnd(id: call.id, output: output, failed: failed))
        }
    }
}
