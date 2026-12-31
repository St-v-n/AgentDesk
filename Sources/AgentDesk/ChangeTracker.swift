import Foundation
import CryptoKit

struct FileChange: Identifiable, Equatable {
    var path: String
    var status: String   // A, M, D, T
    var added: Int
    var deleted: Int
    var isBinary: Bool
    var id: String { path }
}

/// 사용자의 저장소는 건드리지 않고, 앱 폴더의 별도 git 저장소에 스냅샷을 남겨 비교한다.
/// git 저장소가 아닌 폴더에서도, 에이전트가 셸로 바꾼 파일도 잡아낸다.
final class ChangeTracker {
    let project: URL
    private let gitDir: URL
    private let index: URL
    private let queue: DispatchQueue
    /// 같은 프로젝트를 여는 세션들은 저장소를 공유하므로 작업도 한 줄로 처리한다.
    @MainActor private static var queues: [String: DispatchQueue] = [:]

    @MainActor init(project: URL, sessionID: UUID, storage: URL) {
        self.project = project
        let hash = SHA256.hash(data: Data(project.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        gitDir = storage.appendingPathComponent("snapshots/\(hash)")
        index = gitDir.appendingPathComponent("index-\(sessionID.uuidString)")
        queue = Self.queues[gitDir.path] ?? DispatchQueue(label: "agentdesk.tracker", qos: .userInitiated)
        Self.queues[gitDir.path] = queue
    }

    /// 홈 폴더 전체처럼 지나치게 넓은 폴더는 추적하지 않는다.
    static func isTooBroad(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let home = NSHomeDirectory()
        return path == "/" || home == path || home.hasPrefix(path + "/") || path == home + "/Library"
    }

    func snapshot() async -> String? {
        await perform { [self] in
            guard !Self.isTooBroad(project), prepare() else { return nil }
            _ = git(["add", "-A", "--ignore-errors", "."], timeout: 90)
            let result = git(["write-tree"])
            let tree = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return result.status == 0 && !tree.isEmpty ? tree : nil
        }
    }

    func changes(from base: String, to tree: String) async -> [FileChange] {
        await perform { [self] in
            let flags = ["diff-tree", "-r", "-z", "--no-renames"]
            let names = git(flags + ["--name-status", base, tree]).output.components(separatedBy: "\0")
            var status: [String: String] = [:]
            for i in stride(from: 0, to: names.count - 1, by: 2) { status[names[i + 1]] = names[i] }
            return git(flags + ["--numstat", base, tree]).output.components(separatedBy: "\0").compactMap { row in
                let parts = row.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3 else { return nil }
                return FileChange(path: parts[2], status: status[parts[2]] ?? "M",
                                  added: Int(parts[0]) ?? 0, deleted: Int(parts[1]) ?? 0, isBinary: parts[0] == "-")
            }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
    }

    func patch(for path: String, from base: String, to tree: String) async -> String {
        await perform { [self] in
            git(["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", base, tree, "--", path]).output
        }
    }

    struct RestoreResult { var restored: [String]; var failed: [String] }

    /// 파일을 `tree` 상태로 돌린다. paths가 nil이면 바뀐 파일 전부. `now`는 방금 찍은 스냅샷이어야 한다.
    func restore(_ paths: [String]?, from now: String, to tree: String) async -> RestoreResult {
        await perform { [self] in
            func differing(_ from: String) -> [(status: String, path: String)] {
                let parts = git(["diff-tree", "-r", "-z", "--no-renames", "--name-status", from, tree]).output.components(separatedBy: "\0")
                let all = stride(from: 0, to: parts.count - 1, by: 2).map { (status: parts[$0], path: parts[$0 + 1]) }
                guard let paths else { return all }
                let wanted = Set(paths)
                return all.filter { wanted.contains($0.path) }
            }
            func withList<T>(_ list: [String], _ work: (URL) -> T) -> T {
                let file = gitDir.appendingPathComponent("restore-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: file) }
                try? Data(list.map { $0 + "\0" }.joined().utf8).write(to: file)
                return work(file)
            }
            func checkout(_ list: [String]) {
                guard !list.isEmpty else { return }
                withList(list) { _ = git(["checkout", "-q", "--pathspec-from-file=\($0.path)", "--pathspec-file-nul", tree], timeout: 120) }
            }
            let all = differing(now)
            let writes = all.filter { $0.status != "D" }.map(\.path)
            var deletes = all.filter { $0.status == "D" }.map(\.path)
            // .gitignore를 먼저 되돌려, 원래 무시되던 파일(.env 등)이 새 파일로 오인돼 지워지지 않게 한다.
            let ignores = writes.filter { ($0 as NSString).lastPathComponent == ".gitignore" }
            checkout(ignores)
            if !ignores.isEmpty, !deletes.isEmpty {
                let result = withList(deletes) { git(["check-ignore", "--no-index", "-z", "--stdin"], input: $0, literal: false) }
                // 0은 무시 대상 있음, 1은 없음. 그 밖의 오류라면 판단할 수 없으니 아무것도 지우지 않는다.
                if result.status > 1 || result.status < 0 { deletes = [] }
                deletes.removeAll(where: Set(result.output.components(separatedBy: "\0")).contains)
            }
            for path in deletes { removeFile(path) }
            checkout(writes.filter { !ignores.contains($0) })

            _ = git(["add", "-A", "--ignore-errors", "."], timeout: 90)
            let after = git(["write-tree"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
            let attempted = Set(writes + deletes)
            let failed = differing(after).map(\.path).filter(attempted.contains)
            return RestoreResult(restored: attempted.subtracting(failed).sorted(), failed: failed)
        }
    }

    /// 파일만 지우고, 그래서 비게 된 폴더를 정리한다. 폴더(중첩 저장소)는 건드리지 않는다.
    private func removeFile(_ path: String) {
        let manager = FileManager.default
        var url = project.appendingPathComponent(path)
        guard let type = (try? manager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType, type != .typeDirectory,
              (try? manager.removeItem(at: url)) != nil else { return }
        while true {
            url.deleteLastPathComponent()
            guard url.path.hasPrefix(project.path + "/"), (try? manager.contentsOfDirectory(atPath: url.path))?.isEmpty == true,
                  (try? manager.removeItem(at: url)) != nil else { return }
        }
    }

    func removeIndex() { queue.async { [index] in try? FileManager.default.removeItem(at: index) } }

    /// 이 프로젝트의 스냅샷을 모두 지운다.
    func removeAll() async { await perform { [self] in try? FileManager.default.removeItem(at: gitDir) } }

    /// 남은 세션이 쓰는 스냅샷만 두고, 어디에서도 쓰지 않는 파일 사본을 지운다.
    func prune(keeping trees: [String]) async {
        await perform { [self] in
            guard FileManager.default.fileExists(atPath: gitDir.path) else { return }
            // 인덱스가 지워질 사본을 가리키지 않도록 함께 비운다. 다음 스냅샷 때 다시 만들어진다.
            let files = (try? FileManager.default.contentsOfDirectory(at: gitDir, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasPrefix("index-") { try? FileManager.default.removeItem(at: file) }
            _ = git(["prune", "--expire=now"] + trees, timeout: 120)
        }
    }

    private func perform<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: work()) } }
    }

    private func prepare() -> Bool {
        if FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("HEAD").path) { return true }
        try? FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        guard git(["init", "-q"]).status == 0 else { return false }
        let excludes = [".DS_Store", "node_modules/", ".build/", ".venv/", "venv/", "__pycache__/", ".next/",
                        "DerivedData/", ".gradle/", "Pods/", ".turbo/", ".cache/"].joined(separator: "\n") + "\n"
        let info = gitDir.appendingPathComponent("info")
        try? FileManager.default.createDirectory(at: info, withIntermediateDirectories: true)
        try? excludes.write(to: info.appendingPathComponent("exclude"), atomically: true, encoding: .utf8)
        return true
    }

    private func git(_ args: [String], input: URL? = nil, literal: Bool = true, timeout: TimeInterval = 30) -> ShellEnvironment.Result {
        var env = ShellEnvironment.environment.filter { !$0.key.hasPrefix("GIT_") }
        env["GIT_DIR"] = gitDir.path
        env["GIT_WORK_TREE"] = project.path
        env["GIT_INDEX_FILE"] = index.path
        // 사용자 설정(필터, autocrlf 등)의 영향을 받지 않게 한다.
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        let base = (literal ? ["--literal-pathspecs"] : []) + ["-c", "core.quotePath=false", "-c", "core.autocrlf=false", "-c", "core.safecrlf=false"]
        return ShellEnvironment.run("/usr/bin/git", base + args, environment: env, directory: project, input: input, timeout: timeout)
    }
}
