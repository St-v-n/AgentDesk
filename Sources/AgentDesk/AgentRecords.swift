import Foundation

/// 에이전트 CLI가 자기 폴더에 남긴 세션 기록. 세션 ID가 정확히 일치하는 것만 다룬다.
enum AgentRecords {
    static func files(_ agent: AgentKind, sessionID: String, environment: [String: String] = ShellEnvironment.environment) -> [URL] {
        // ID를 경로에 쓰므로 UUID가 아니면 아무것도 찾지 않는다.
        guard UUID(uuidString: sessionID) != nil else { return [] }
        let manager = FileManager.default
        func root(_ key: String, _ name: String) -> URL {
            URL(fileURLWithPath: environment[key] ?? NSHomeDirectory() + "/" + name)
        }
        var result: [URL] = []
        switch agent {
        case .claude:
            let root = root("CLAUDE_CONFIG_DIR", ".claude")
            let projects = (try? manager.contentsOfDirectory(at: root.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
            for project in projects {
                result += [project.appendingPathComponent(sessionID + ".jsonl"), project.appendingPathComponent(sessionID)]
            }
            result += ["file-history", "session-env"].map { root.appendingPathComponent($0).appendingPathComponent(sessionID) }
        case .codex:
            let root = root("CODEX_HOME", ".codex")
            for folder in ["sessions", "archived_sessions"] {
                let all = manager.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
                while let file = all?.nextObject() as? URL {
                    if file.lastPathComponent.hasPrefix("rollout-"), file.lastPathComponent.hasSuffix("-\(sessionID).jsonl") { result.append(file) }
                }
            }
        }
        return result.filter { manager.fileExists(atPath: $0.path) }
    }

    static func delete(_ sessions: [(agent: AgentKind, id: String)]) {
        for session in sessions {
            for file in files(session.agent, sessionID: session.id) { try? FileManager.default.removeItem(at: file) }
        }
    }
}
