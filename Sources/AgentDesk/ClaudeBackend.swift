import Foundation

/// `claude -p`의 stream-json 양방향 프로토콜. 프로세스를 대화 내내 유지해서
/// 백그라운드 개발 서버 등이 턴이 끝나도 살아 있게 한다.
final class ClaudeBackend: AgentBackend {
    var onEvent: ((AgentEvent) -> Void)?
    private let directory: URL
    private var resumeID: String?
    private var process: LineProcess?
    private var generation = 0
    private var model = ""
    private var mode = ""
    private var busy = false
    private var interrupted = false
    /// 작업 중에 보냈지만 아직 읽었다는 응답이 없는 지시
    private var waiting: [String] = []
    private var overdue: [String] = []
    private var answeringModel = ""
    private var options: [String] = []

    init(directory: URL, resumeID: String?) {
        self.directory = directory
        self.resumeID = resumeID
    }

    func send(_ message: AgentMessage, model: String, mode: String) {
        busy = true
        waiting = []
        overdue = []
        interrupted = false
        // 설정이 바뀌었으면 새 옵션으로 다시 시작해 이어 간다.
        if process != nil, options != Self.options() {
            stop()
            busy = true
        }
        if process == nil {
            guard launch(model: model, mode: mode) else { return }
        } else {
            if model != self.model {
                control(model.isEmpty ? ["subtype": "set_model"] : ["subtype": "set_model", "model": model])
            }
            if mode != self.mode { control(["subtype": "set_permission_mode", "mode": mode]) }
        }
        self.model = model
        self.mode = mode
        write(message)
    }

    func steer(_ message: AgentMessage) -> Bool {
        guard busy, process != nil else { return false }
        waiting.append(message.id.uuidString.lowercased())
        write(message)
        return true
    }

    private func write(_ message: AgentMessage) {
        var content: [[String: Any]] = [["type": "text", "text": message.text]]
        for image in message.images {
            guard let data = try? Data(contentsOf: image) else { continue }
            content.append(["type": "image", "source": ["type": "base64", "media_type": Attachments.mediaType(image), "data": data.base64EncodedString()]])
        }
        write(["type": "user", "uuid": message.id.uuidString.lowercased(), "message": ["role": "user", "content": content]])
    }

    private func delivered(_ id: String) {
        waiting.removeAll { $0 == id }
        if let id = UUID(uuidString: id) { onEvent?(.delivered(id)) }
    }

    func respond(to request: ApprovalRequest, _ decision: ApprovalDecision) {
        var body: [String: Any] = ["behavior": "allow", "updatedInput": request.input]
        switch decision {
        case .allow: break
        case .allowForSession:
            // 설정 파일에 남지 않도록 항상 현재 세션 범위로만 허용한다.
            body["updatedPermissions"] = request.suggestions.map { $0.merging(["destination": "session"]) { $1 } }
        case .answers(let answers):
            body["updatedInput"] = request.input.merging(["answers": answers]) { $1 }
        case .deny:
            body = ["behavior": "deny", "message": "사용자가 이 작업을 거부했습니다."]
        }
        write(["type": "control_response",
               "response": ["subtype": "success", "request_id": request.id, "response": body]])
    }

    func interrupt() {
        interrupted = true
        control(["subtype": "interrupt"])
    }

    func stop() {
        generation += 1
        process?.closeInput()
        process?.terminate()
        process = nil
        busy = false
    }

    /// 설정에서 정한 실행 옵션
    static func options() -> [String] {
        var args: [String] = []
        let effort = Preferences.effort(.claude)
        if !effort.isEmpty { args += ["--effort", effort] }
        if !Preferences.allowedTools.isEmpty { args.append("--allowedTools=" + Preferences.allowedTools.joined(separator: ",")) }
        if !Preferences.deniedTools.isEmpty { args.append("--disallowedTools=" + Preferences.deniedTools.joined(separator: ",")) }
        return args
    }

    private func launch(model: String, mode: String) -> Bool {
        guard let path = ShellEnvironment.find("claude") else {
            busy = false
            onEvent?(.turnEnd(error: "claude 명령을 찾을 수 없습니다."))
            return false
        }
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio", "--permission-mode", mode]
        if !model.isEmpty { args += ["--model", model] }
        options = Self.options()
        args += options
        if let resumeID { args += ["--resume", resumeID] }
        generation += 1
        let current = generation
        do {
            process = try LineProcess(executable: path, arguments: args, directory: directory, onLine: { [weak self] line in
                guard let self, self.generation == current else { return }
                self.handle(line)
            }, onExit: { [weak self] status, stderr in
                guard let self, self.generation == current else { return }
                self.process = nil
                if self.busy {
                    self.busy = false
                    let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.onEvent?(.turnEnd(error: "Claude Code가 종료되었습니다 (코드 \(status)). \(reason)"))
                }
            })
            return true
        } catch {
            busy = false
            onEvent?(.turnEnd(error: "Claude Code를 실행하지 못했습니다: \(error.localizedDescription)"))
            return false
        }
    }

    private func write(_ object: [String: Any]) { process?.write(encodeJSON(object) + "\n") }
    private func control(_ request: [String: Any]) {
        write(["type": "control_request", "request_id": UUID().uuidString, "request": request])
    }

    func handle(_ line: String) {
        guard let json = parseJSON(line), let type = json["type"] as? String else { return }
        let isSubagent = json["parent_tool_use_id"] is String
        switch type {
        case "system":
            if json["subtype"] as? String == "init", let id = json["session_id"] as? String {
                resumeID = id
                onEvent?(.sessionID(id))
            }
            if json["subtype"] as? String == "compact_boundary" {
                let after = (json["compact_metadata"] as? [String: Any])?["post_tokens"] as? Int
                onEvent?(.context(after ?? 0))
                onEvent?(.compacted)
                onEvent?(.notice("대화를 압축했습니다"))
            }
            if json["subtype"] as? String == "status", let mode = json["permissionMode"] as? String {
                let normalized = mode == "default" ? "manual" : mode
                self.mode = normalized
                onEvent?(.mode(normalized))
            }
        case "stream_event":
            guard !isSubagent, let event = json["event"] as? [String: Any] else { return }
            if event["type"] as? String == "content_block_start",
               (event["content_block"] as? [String: Any])?["type"] as? String == "text" {
                onEvent?(.textStart)
            } else if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String {
                onEvent?(.textDelta(text))
            }
        case "rate_limit_event":
            let windows = (json["rate_limit_info"] as? [String: Any])?["unifiedWindows"] as? [String: [String: Any]] ?? [:]
            let list = [("five_hour", "5시간 한도"), ("seven_day", "7일 한도")].compactMap { key, name -> UsageLimits.Window? in
                guard let value = windows[key], let used = value["utilization"] as? Double else { return nil }
                return .init(name: name, utilization: used, resetsAt: (value["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) })
            }
            if !list.isEmpty { onEvent?(.limits(list)) }
        case "assistant":
            guard !isSubagent else { return }
            if let message = json["message"] as? [String: Any], let usage = message["usage"] as? [String: Any] {
                let total = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"].reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
                // 앱이 만든 안내 문구("<synthetic>")에는 토큰이 0으로 온다.
                if total > 0 { answeringModel = message["model"] as? String ?? ""; onEvent?(.context(total)) }
            }
            for block in Self.blocks(json) {
                if block["type"] as? String == "text", let text = block["text"] as? String {
                    onEvent?(.text(text))
                } else if block["type"] as? String == "tool_use", let id = block["id"] as? String,
                          let name = block["name"] as? String {
                    let input = block["input"] as? [String: Any] ?? [:]
                    onEvent?(.toolStart(ToolCall(id: id, name: name, title: Self.title(name, input),
                                                 detail: Self.detail(name, input),
                                                 filePath: input["file_path"] as? String)))
                }
            }
        case "user":
            guard !isSubagent else { return }
            if json["isReplay"] as? Bool == true {
                if let id = json["uuid"] as? String, waiting.contains(id) { delivered(id) }
                return
            }
            for block in Self.blocks(json) where block["type"] as? String == "tool_result" {
                guard let id = block["tool_use_id"] as? String else { continue }
                var output = block["content"] as? String ?? ""
                if let parts = block["content"] as? [[String: Any]] {
                    output = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                }
                onEvent?(.toolEnd(id: id, output: output, failed: block["is_error"] as? Bool ?? false))
            }
        case "control_request":
            guard let id = json["request_id"] as? String, let request = json["request"] as? [String: Any] else { return }
            guard request["subtype"] as? String == "can_use_tool" else {
                write(["type": "control_response",
                       "response": ["subtype": "error", "request_id": id, "error": "unsupported"]])
                return
            }
            onEvent?(.approval(Self.approval(id, request)))
        case "control_cancel_request":
            if let id = json["request_id"] as? String { onEvent?(.approvalCancelled(id)) }
        case "result":
            let models = (json["model_usage_since_last_result"] ?? json["modelUsage"]) as? [String: [String: Any]] ?? [:]
            let main = models.first { !answeringModel.isEmpty && $0.key.hasPrefix(answeringModel) }?.value
            if !models.isEmpty {
                onEvent?(.usage(window: main?["contextWindow"] as? Int, cost: models.values.reduce(0) { $0 + ($1["costUSD"] as? Double ?? 0) }))
            }
            // 답변 도중 받은 지시는 결과 직후 새 턴으로 이어지므로 아직 끝난 것이 아니다.
            overdue.filter(waiting.contains).forEach(delivered)
            overdue = waiting
            if !waiting.isEmpty {
                interrupted = false
                let expected = waiting, current = generation
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                    // 읽었다는 응답이 끝내 오지 않으면 화면이 계속 작업 중으로 남지 않게 끝낸다.
                    guard let self, self.generation == current, self.busy, !self.waiting.isEmpty, self.waiting == expected else { return }
                    expected.forEach(self.delivered)
                    self.busy = false
                    self.onEvent?(.turnEnd(error: nil))
                }
                return
            }
            busy = false
            var message: String?
            if json["is_error"] as? Bool == true || (json["subtype"] as? String ?? "success") != "success" {
                message = json["result"] as? String
                    ?? (json["errors"] as? [String])?.joined(separator: "\n")
                    ?? "요청을 완료하지 못했습니다."
            }
            if interrupted { message = nil }
            onEvent?(.turnEnd(error: message))
        default: break
        }
    }

    private static func blocks(_ json: [String: Any]) -> [[String: Any]] {
        (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
    }

    static func title(_ name: String, _ input: [String: Any]) -> String {
        for key in ["file_path", "command", "pattern", "url", "query", "description", "skill", "path"] {
            if let value = input[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }

    static func detail(_ name: String, _ input: [String: Any]) -> String {
        if let command = input["command"] as? String { return command }
        if let old = input["old_string"] as? String, let new = input["new_string"] as? String {
            func prefix(_ text: String, _ mark: String) -> String {
                text.isEmpty ? "" : text.components(separatedBy: "\n").map { mark + $0 }.joined(separator: "\n")
            }
            return [prefix(old, "- "), prefix(new, "+ ")].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if let content = input["content"] as? String { return content }
        return input.isEmpty ? "" : encodeJSON(input, pretty: true)
    }

    static func approval(_ id: String, _ request: [String: Any]) -> ApprovalRequest {
        let name = request["tool_name"] as? String ?? "도구"
        let input = request["input"] as? [String: Any] ?? [:]
        var result = ApprovalRequest(id: id, toolName: name, title: title(name, input), detail: detail(name, input))
        result.input = input
        result.suggestions = request["permission_suggestions"] as? [[String: Any]] ?? []
        if name == "ExitPlanMode" { result.plan = input["plan"] as? String }
        if name == "AskUserQuestion" {
            result.questions = (input["questions"] as? [[String: Any]] ?? []).map { q in
                Question(text: q["question"] as? String ?? "", header: q["header"] as? String ?? "",
                         multiSelect: q["multiSelect"] as? Bool ?? false,
                         options: (q["options"] as? [[String: Any]] ?? []).map {
                             .init(label: $0["label"] as? String ?? "", description: $0["description"] as? String ?? "")
                         })
            }
        }
        return result
    }
}
