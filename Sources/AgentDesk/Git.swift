import Foundation

/// 사용자의 git 저장소에 대한 작업. 사용자가 화면에서 직접 누른 것만 실행한다.
struct Git {
    let folder: URL

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }
    struct File: Identifiable, Equatable {
        var status: String
        var path: String
        var id: String { path }
    }
    struct State: Equatable {
        var root: String
        /// 저장소 최상위에서 본 현재 폴더("src/" 형식, 최상위면 빈 문자열)
        var prefix: String
        /// 브랜치에 있지 않으면 nil
        var branch: String?
        var files: [File]
        var remote: String?
        var defaultBranch: String?
        /// 원격에 아직 없는 커밋
        var unpushed: Int
        var lastSubject: String
    }

    private func run(_ tool: String, _ args: [String], at directory: String? = nil, input: URL? = nil, timeout: TimeInterval = 30) throws -> String {
        guard let path = ShellEnvironment.find(tool) else { throw Failure(message: "\(tool) 명령을 찾을 수 없습니다.") }
        var env = ShellEnvironment.environment
        // 화면 없이 실행하므로 입력을 기다리다 멈추지 않게 한다.
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_EDITOR"] = "true"
        env["GH_PROMPT_DISABLED"] = "1"
        env["NO_COLOR"] = "1"
        let result = ShellEnvironment.run("/bin/sh", ["-c", "exec \"$0\" \"$@\" 2>&1", path] + args, environment: env,
                                          directory: directory.map { URL(fileURLWithPath: $0) } ?? folder, input: input, timeout: timeout)
        let output = result.output.trimmingCharacters(in: .newlines)
        guard result.status == 0 else {
            throw Failure(message: output.isEmpty ? "\(tool) \(args.first ?? "")이(가) 실패했습니다 (코드 \(result.status))." : String(output.suffix(2000)))
        }
        return output
    }
    private func git(_ args: String..., at directory: String? = nil) throws -> String { try run("git", args, at: directory) }

    private func background<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
        }
    }

    static func parseStatus(_ output: String) -> [File] {
        output.components(separatedBy: "\0").compactMap { entry in
            guard entry.count > 3 else { return nil }
            let code = entry.prefix(2)
            let status = code == "??" || code.contains("A") ? "A" : code.contains("D") ? "D" : code.contains("U") ? "U" : "M"
            return File(status: status, path: String(entry.dropFirst(3)))
        }
    }

    func state() async throws -> State {
        try await background { [self] in
            guard let root = try? git("rev-parse", "--show-toplevel") else { throw Failure(message: "git 저장소가 아닙니다.") }
            let remotes = ((try? git("remote")) ?? "").components(separatedBy: "\n").filter { !$0.isEmpty }
            let remote = remotes.contains("origin") ? "origin" : remotes.first
            var defaultBranch: String?
            if let remote {
                defaultBranch = (try? git("symbolic-ref", "--short", "refs/remotes/\(remote)/HEAD")).map { String($0.dropFirst(remote.count + 1)) }
                    ?? ["main", "master"].first { (try? git("show-ref", "--verify", "refs/remotes/\(remote)/\($0)")) != nil }
            }
            return State(root: root, prefix: (try? git("rev-parse", "--show-prefix")) ?? "",
                         branch: try? git("symbolic-ref", "--short", "HEAD"),
                         files: Self.parseStatus(try git("status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", at: root)),
                         remote: remote, defaultBranch: defaultBranch,
                         unpushed: remote.flatMap { r in (try? git("rev-list", "--count", "HEAD", "--not", "--remotes=\(r)")).flatMap { Int($0) } } ?? 0,
                         lastSubject: (try? git("log", "-1", "--format=%s")) ?? "")
        }
    }

    /// 고른 파일만 커밋한다. 이미 스테이징해 둔 다른 파일은 그대로 둔다.
    func commit(_ paths: [String], message: String, newBranch: String?, root: String) async throws -> String {
        try await background { [self] in
            if let newBranch { _ = try git("switch", "-c", newBranch, at: root) }
            let list = FileManager.default.temporaryDirectory.appendingPathComponent("agentdesk-commit-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: list) }
            try Data(paths.map { $0 + "\0" }.joined().utf8).write(to: list)
            let from = ["--pathspec-from-file=\(list.path)", "--pathspec-file-nul"]
            _ = try run("git", ["--literal-pathspecs", "add", "-A"] + from, at: root, timeout: 120)
            // 커밋 훅이 오래 걸릴 수 있다.
            _ = try run("git", ["--literal-pathspecs", "commit", "-m", message, "--only"] + from, at: root, timeout: 600)
            return try git("log", "-1", "--format=%h %s", at: root)
        }
    }

    func push(remote: String, branch: String) async throws {
        _ = try await background { [self] in try run("git", ["push", "-u", remote, "refs/heads/\(branch):refs/heads/\(branch)"], timeout: 300) }
    }

    /// 만든(또는 이미 있는) PR 주소를 돌려준다.
    func createPullRequest(title: String, body: String, branch: String, draft: Bool) async throws -> URL {
        try await background { [self] in
            let output: String
            do {
                output = try run("gh", ["pr", "create", "--title", title, "--body", body, "--head", branch] + (draft ? ["--draft"] : []), timeout: 120)
            } catch let error as Failure {
                guard error.message.contains("already exists"), let url = Self.pullRequestURL(error.message) else { throw error }
                return url
            }
            guard let url = Self.pullRequestURL(output) else { throw Failure(message: output) }
            return url
        }
    }
    static func pullRequestURL(_ text: String) -> URL? {
        text.matches(of: /https:\/\/\S+\/pull\/\d+/).last.flatMap { URL(string: String($0.0)) }
    }

    struct Repository: Decodable, Identifiable, Equatable {
        var nameWithOwner: String
        var description: String?
        var isPrivate: Bool
        var id: String { nameWithOwner }
    }

    static func repositories() async throws -> [Repository] {
        let git = Git(folder: FileManager.default.homeDirectoryForCurrentUser)
        return try await git.background {
            let output = try git.run("gh", ["repo", "list", "--limit", "200", "--json", "nameWithOwner,description,isPrivate"], timeout: 60)
            // 업데이트 안내 같은 줄이 앞뒤에 섞여도 목록만 읽는다.
            guard let start = output.range(of: "[")?.lowerBound, let end = output.range(of: "]", options: .backwards)?.upperBound, start < end,
                  let list = try? JSONDecoder().decode([Repository].self, from: Data(output[start..<end].utf8)) else { throw Failure(message: "저장소 목록을 읽지 못했습니다.") }
            return list
        }
    }

    static func isRepositoryName(_ text: String) -> Bool {
        text.wholeMatch(of: /(?:https:\/\/github\.com\/)?[A-Za-z0-9][\w.-]*\/[\w.-]+/) != nil
    }

    /// 현재 폴더 아래에 저장소를 내려받고 그 폴더를 돌려준다.
    func clone(_ repository: String) async throws -> URL {
        try await background { [self] in
            guard Self.isRepositoryName(repository) else { throw Failure(message: "저장소 이름이 올바르지 않습니다: \(repository)") }
            var name = (repository as NSString).lastPathComponent
            if name.hasSuffix(".git") { name.removeLast(4) }
            let target = folder.appendingPathComponent(name)
            guard ![".", "..", ""].contains(name), !FileManager.default.fileExists(atPath: target.path) else { throw Failure(message: "같은 이름의 폴더가 이미 있습니다: \(target.path)") }
            _ = try run("gh", ["repo", "clone", repository, target.path], timeout: 1800)
            return target
        }
    }

    /// 새 브랜치(이미 있으면 그 브랜치)를 별도 폴더에 꺼낸다. 작업할 폴더와 저장소 위치를 돌려준다.
    func addWorktree(branch: String, under base: URL) async throws -> (worktree: Worktree, folder: URL) {
        try await background { [self] in
            guard let root = try? git("rev-parse", "--show-toplevel") else { throw Failure(message: "git 저장소가 아닙니다.") }
            guard (try? git("rev-parse", "--verify", "HEAD")) != nil else { throw Failure(message: "커밋이 하나도 없는 저장소에서는 worktree를 만들 수 없습니다.") }
            guard !branch.hasPrefix("-"), (try? git("check-ref-format", "--branch", branch)) != nil else { throw Failure(message: "브랜치 이름으로 쓸 수 없습니다: \(branch)") }
            let parent = base.appendingPathComponent((root as NSString).lastPathComponent)
            let name = branch.replacingOccurrences(of: "/", with: "-")
            var path = parent.appendingPathComponent(name), number = 2
            while FileManager.default.fileExists(atPath: path.path) { path = parent.appendingPathComponent("\(name)-\(number)"); number += 1 }
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let exists = (try? git("show-ref", "--verify", "refs/heads/\(branch)")) != nil
            _ = try run("git", ["worktree", "add"] + (exists ? [path.path, branch] : ["-b", branch, path.path]), at: root, timeout: 300)
            let inner = path.appendingPathComponent((try? git("rev-parse", "--show-prefix")) ?? "")
            let folder = FileManager.default.fileExists(atPath: inner.path) ? URL(fileURLWithPath: Session.normalize(inner.path, in: path)) : path
            return (Worktree(path: path.path, repository: self.folder.path, branch: branch), folder)
        }
    }

    /// 커밋하지 않은 변경이 있으면 git이 거부한다. 브랜치는 남는다.
    static func removeWorktree(_ worktree: Worktree) async throws {
        let git = Git(folder: URL(fileURLWithPath: worktree.repository))
        _ = try await git.background { try git.run("git", ["worktree", "remove", worktree.path], timeout: 120) }
    }
}

struct Worktree: Codable, Equatable {
    var path: String
    /// 제거한 뒤 돌아갈 원래 폴더
    var repository: String
    var branch: String
}
