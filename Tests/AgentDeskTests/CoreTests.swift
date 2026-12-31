import XCTest
@testable import AgentDesk

final class CoreTests: XCTestCase {
    var temp: URL!
    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("agentdesk-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: temp.appendingPathComponent("project"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: temp) }
    var project: URL { temp.appendingPathComponent("project") }
    func write(_ name: String, _ text: String) throws {
        let url = project.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testLinksStopBeforeKoreanAndPunctuation() {
        let text = "http://localhost:3000에서 확인하고 (https://example.com/a_(b)). 그리고 https://x.dev/p?q=1."
        XCTAssertEqual(LinkFinder.urls(in: [text]).map(\.absoluteString),
                       ["http://localhost:3000", "https://example.com/a_(b)", "https://x.dev/p?q=1"])
        let rendered = InlineMarkdown.render("**http://localhost:3000**에서 `src/App.tsx:12` [문서](https://a.com)")
        XCTAssertEqual(rendered.runs.compactMap { $0.link?.absoluteString },
                       ["http://localhost:3000", "agentdesk-file:src/App.tsx:12", "https://a.com"])
        let bare = InlineMarkdown.render("http://localhost:3000에서")
        XCTAssertEqual(bare.runs.compactMap { $0.link?.absoluteString }, ["http://localhost:3000"])
    }

    func testMarkdownBlocks() {
        let blocks = MarkdownBlock.parse("# 제목\n본문\n- 하나\n  1. 둘\n```swift\nlet a = 1\n\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n> 인용")
        XCTAssertEqual(blocks, [.heading(1, "제목"), .paragraph("본문"), .item(indent: 0, marker: "•", text: "하나"),
                                .item(indent: 1, marker: "1.", text: "둘"), .code(language: "swift", text: "let a = 1\n"),
                                .table([["a", "b"], ["1", "2"]]), .quote("인용")])
        XCTAssertEqual(MarkdownBlock.parse("```\n아직 스트리밍"), [.code(language: "", text: "아직 스트리밍")])
    }

    func testDiffParserKeepsLinesThatLookLikeHeaders() {
        let lines = CodeHTML.parseDiff("--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@ f\n--- old\n same\n+++ new\n\\ No newline at end of file\n")
        XCTAssertEqual(lines.map(\.kind), [.hunk, .removed, .context, .added])
        XCTAssertEqual(lines[1].text, "-- old")
        XCTAssertEqual(lines[3].new, 2)
    }

    func testHighlightEscapesAndSplitsMultilineTokens() {
        XCTAssertEqual(CodeHTML.highlight("/*a\n<b>*/", language: "js"), "<span class=t1>/*a</span>\n<span class=t1>&lt;b&gt;*/</span>")
        XCTAssertFalse(CodeHTML.diff("@@ -0,0 +1 @@\n+<script>alert(1)</script>", path: "a.txt").contains("<script>"))
    }

    func testResolveAndAddress() {
        XCTAssertEqual(Session.resolve("src/a.ts:12", in: project), OpenFile(path: project.path + "/src/a.ts", line: 12))
        XCTAssertEqual(Session.resolve("/x/a.ts#L3", in: project), OpenFile(path: "/x/a.ts", line: 3))
        XCTAssertEqual(BrowserModel.url(from: "localhost:3000")?.absoluteString, "http://localhost:3000")
        XCTAssertEqual(BrowserModel.url(from: "example.com")?.absoluteString, "https://example.com")
    }

    @MainActor func testTrackerSeesEveryKindOfChangeWithoutTouchingProject() async throws {
        try write("수정 파일.txt", "a\nb\n"); try write("gone.txt", "x\n"); try write(".gitignore", "secret\n")
        let tracker = ChangeTracker(project: project, sessionID: UUID(), storage: temp.appendingPathComponent("store"))
        let first = await tracker.snapshot()
        let base = try XCTUnwrap(first)
        try write("수정 파일.txt", "a\nc\n"); try write("dir/new.txt", "1\n2\n"); try write("secret", "s"); try write("node_modules/m.js", "m")
        try FileManager.default.removeItem(at: project.appendingPathComponent("gone.txt"))
        let second = await tracker.snapshot()
        let now = try XCTUnwrap(second)
        let changes = await tracker.changes(from: base, to: now)
        XCTAssertEqual(Set(changes.map { "\($0.status) \($0.path) \($0.added) \($0.deleted)" }),
                       ["A dir/new.txt 2 0", "D gone.txt 0 1", "M 수정 파일.txt 1 1"])
        let patch = await tracker.patch(for: "수정 파일.txt", from: base, to: now)
        XCTAssertEqual(CodeHTML.parseDiff(patch).map(\.text), ["", "a", "b", "c"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(".git").path))
        XCTAssertTrue(ChangeTracker.isTooBroad(URL(fileURLWithPath: NSHomeDirectory())))
    }

    func testCommands() {
        XCTAssertEqual(Command.parse("codex"), .agent(.codex, prompt: nil))
        XCTAssertEqual(Command.parse("codex \"버그 고쳐줘\""), .agent(.codex, prompt: "버그 고쳐줘"))
        XCTAssertEqual(Command.parse("/claude 이어서 해줘"), .agent(.claude, prompt: "이어서 해줘"))
        XCTAssertEqual(Command.parse("codex 랑 비교해줘"), .prompt("codex 랑 비교해줘"))
        XCTAssertEqual(Command.parse("/model opus"), .model("opus"))
        XCTAssertEqual(Command.parse("cd ../x"), .cd("../x"))
        XCTAssertEqual(Command.parse("cd 명령이 뭐야?"), .prompt("cd 명령이 뭐야?"))
        XCTAssertEqual(Command.parse("!git status"), .shell("git status"))
        XCTAssertEqual(Command.parse("/compact"), .prompt("/compact"))
        XCTAssertEqual(Command.directory("..", from: project)?.path, temp.path)
        XCTAssertNil(Command.directory("없는폴더", from: project))
    }

    func testSwitchingAgentsKeepsEachThreadAndHandsOffOnlyUnseen() throws {
        // seen·parked가 없던 이전 버전의 기록
        let old = #"{"id":"11111111-1111-1111-1111-111111111111","agent":"claude","folder":"/p","title":"t","model":"opus","mode":"plan","agentSessionID":"c1","updatedAt":0,"items":[{"id":"11111111-1111-1111-1111-111111111112","kind":"user","text":"A"}]}"#
        var record = try JSONDecoder().decode(SessionRecord.self, from: Data(old.utf8))
        XCTAssertTrue(record.unseenItems.isEmpty)
        record.switchAgent(to: .codex)
        XCTAssertEqual(record.mode, "read-only")
        XCTAssertNil(record.agentSessionID)
        XCTAssertEqual(record.unseenItems.map(\.text), ["A"])
        record.agentSessionID = "x1"
        record.items.append(ChatItem(kind: .assistant, text: "B", agent: .codex))
        record.seen = record.items.count
        record.switchAgent(to: .claude)
        XCTAssertEqual([record.model, record.mode, record.agentSessionID], ["opus", "plan", "c1"])
        XCTAssertEqual(record.unseenItems.map(\.text), ["B"])
        let prompt = Handoff.prompt("다음", unseen: Array(record.unseenItems))
        XCTAssertTrue(prompt.contains("[Codex] B") && prompt.hasSuffix("다음"))
        XCTAssertEqual(Handoff.prompt("다음", unseen: []), "다음")
    }

    @MainActor func testShellCdMovesProjectAndKeepsConversation() async throws {
        try write("하위 폴더/a.txt", "1\n")
        let session = Session(record: SessionRecord(agent: .claude, folder: project.path, mode: "manual", agentSessionID: "c1"),
                              storage: temp.appendingPathComponent("store"), save: {})
        func run(_ text: String) async throws {
            session.draft = text
            session.submit()
            for _ in 0..<200 where session.isRunning { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(session.isRunning)
        }
        let sub = project.path + "/하위 폴더"
        try await run("!ls; (cd '하위 폴더')")
        XCTAssertEqual(session.record.folder, project.path)
        let base = session.record.baseTree
        XCTAssertNotNil(base)
        try await run("!cd '하위 폴더' && ls; exit 3")
        XCTAssertEqual(session.folder.path, sub)
        XCTAssertEqual(session.record.agentSessionID, "c1")
        XCTAssertNil(session.record.baseTree)
        try await run("!pwd; echo 2 > b.txt")
        XCTAssertEqual(session.record.items.last?.tool?.output, sub)
        for _ in 0..<60 where session.changes.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(session.changes.map(\.path), ["b.txt"])
        try await run("cd ..")
        XCTAssertEqual(session.folder.path, project.path)
        XCTAssertEqual(session.record.baseTree, base)
        try await run("!cd 없는폴더")
        XCTAssertEqual(session.folder.path, project.path)
        try await run("!cd ~")
        XCTAssertEqual(session.folder.path, NSHomeDirectory())
        XCTAssertTrue(session.trackingFailed)
    }

    @MainActor func testSessionsStayInRecentOrder() throws {
        setenv("AGENTDESK_HOME", temp.appendingPathComponent("home").path, 1)
        defer { unsetenv("AGENTDESK_HOME") }
        let folder = temp.appendingPathComponent("home/sessions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, title) in ["오래됨", "중간", "최근"].enumerated() {
            let record = SessionRecord(agent: .claude, folder: project.path, title: title, mode: "manual",
                                       updatedAt: Date(timeIntervalSince1970: Double(index)), items: [ChatItem(kind: .user, text: "x")])
            try JSONEncoder().encode(record).write(to: folder.appendingPathComponent("\(record.id.uuidString).json"))
        }
        let store = Store()
        XCTAssertEqual(store.sessions.map(\.record.title), ["최근", "중간", "오래됨"])
        let oldest = store.sessions[2]
        store.selection = oldest.id
        oldest.move(to: temp)
        XCTAssertEqual(store.sessions.map(\.record.title), ["최근", "중간", "오래됨"])
        oldest.record.updatedAt = Date()
        store.save(oldest.id)
        XCTAssertEqual(store.sessions.map(\.record.title), ["오래됨", "최근", "중간"])
        XCTAssertEqual(store.selected?.id, oldest.id)

        // 단축키: 목록 순서대로 옮기고 끝에서 이어진다. 없는 번호는 무시한다.
        store.moveSelection(-1)
        XCTAssertEqual(store.selected?.record.title, "중간")
        store.moveSelection(1)
        XCTAssertEqual(store.selected?.record.title, "오래됨")
        store.selectSession(at: 1)
        store.selectSession(at: 8)
        XCTAssertEqual(store.selected?.record.title, "최근")
    }

    @MainActor func testCloseKeepsRecordsAndPurgeRemovesOnlyThatSession() async throws {
        setenv("AGENTDESK_HOME", temp.appendingPathComponent("home").path, 1)
        defer { unsetenv("AGENTDESK_HOME") }
        let manager = FileManager.default
        let store = Store()
        func make(_ name: String) async throws -> Session {
            store.open(folder: project)
            let session = store.selected!
            session.draft = "!echo \(name) > \(name).txt"
            session.submit()
            for _ in 0..<100 where session.isRunning { try await Task.sleep(for: .milliseconds(50)) }
            try await Task.sleep(for: .milliseconds(600))
            return session
        }
        let a = try await make("a"), b = try await make("b")
        XCTAssertEqual(store.openSessions.count, 2)
        let json = temp.appendingPathComponent("home/sessions/\(a.id.uuidString).json")

        store.close(a)
        XCTAssertEqual(store.closedSessions.map(\.id), [a.id])
        XCTAssertEqual(store.selected?.id, b.id)
        XCTAssertTrue(manager.fileExists(atPath: json.path))
        a.draft = "!touch no.txt"
        a.submit()
        XCTAssertFalse(a.isRunning)
        XCTAssertEqual(Store().closedSessions.map(\.id), [a.id])
        store.reopen(a)
        XCTAssertEqual(store.closedSessions.count, 0)
        XCTAssertEqual(store.selected?.id, a.id)

        store.close(a)
        await store.purge([a]).value
        XCTAssertFalse(manager.fileExists(atPath: json.path))
        XCTAssertTrue(manager.fileExists(atPath: project.appendingPathComponent("a.txt").path))
        // 남은 세션의 비교는 계속 동작해야 한다.
        b.changes = []
        b.refreshChanges()
        for _ in 0..<60 where b.changes.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(b.changes.map(\.path), ["b.txt"])

        store.close(b)
        await store.purge([b]).value
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: temp.appendingPathComponent("home/snapshots").path), [])
        XCTAssertEqual(store.openSessions.count, 1)
    }

    func testAgentRecordsMatchExactSessionOnly() throws {
        let id = "00000000-0000-4000-8000-000000000000", other = "00000000-0000-4000-8000-000000000001"
        for name in ["projects/p/\(id).jsonl", "projects/p/\(other).jsonl", "projects/q/\(id)/x", "file-history/\(id)/x", "session-env/\(other)/x",
                     "sessions/2026/12/31/rollout-2026-12-31T10-00-00-\(id).jsonl", "sessions/2026/12/31/rollout-2026-12-31T10-00-00-\(other).jsonl"] {
            try write(name, "x")
        }
        let env = ["CLAUDE_CONFIG_DIR": project.path, "CODEX_HOME": project.path]
        func names(_ agent: AgentKind, _ id: String) -> [String] {
            AgentRecords.files(agent, sessionID: id, environment: env)
                .map { $0.resolvingSymlinksInPath().path.replacingOccurrences(of: project.resolvingSymlinksInPath().path + "/", with: "") }.sorted()
        }
        XCTAssertEqual(names(.claude, id), ["file-history/\(id)", "projects/p/\(id).jsonl", "projects/q/\(id)"])
        XCTAssertEqual(names(.codex, id), ["sessions/2026/12/31/rollout-2026-12-31T10-00-00-\(id).jsonl"])
        XCTAssertEqual(names(.claude, "../projects"), [])
        XCTAssertEqual(names(.claude, ""), [])
    }

    @MainActor func testRevertRestoresFilesAndCanBeUndone() async throws {
        try write("a.txt", "1\n"); try write("gone.txt", "g\n"); try write(".gitignore", ".env\n"); try write(".env", "SECRET"); try write("run.sh", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: project.path + "/run.sh")
        let session = Session(record: SessionRecord(agent: .claude, folder: project.path, mode: "manual"), storage: temp.appendingPathComponent("store"), save: {})
        func run(_ text: String) async throws {
            session.draft = text
            session.submit()
            for _ in 0..<200 where session.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        }
        func read(_ name: String) -> String? { try? String(contentsOf: project.appendingPathComponent(name), encoding: .utf8) }
        try await run("!echo 2 > a.txt; rm gone.txt run.sh; mkdir -p new/deep; echo n > new/deep/n.txt; : > .gitignore")
        try await run("!echo 3 > a.txt")
        let second = try XCTUnwrap(session.revertTree(for: session.record.items.last!))
        await session.revert(nil, to: second)
        XCTAssertEqual(read("a.txt"), "2\n")
        XCTAssertNil(read("gone.txt"))

        await session.revert(nil, to: try XCTUnwrap(session.record.baseTree))
        XCTAssertEqual(read("a.txt"), "1\n")
        XCTAssertEqual(read("gone.txt"), "g\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.path + "/new"))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: project.path + "/run.sh"))
        // .gitignore가 바뀌는 바람에 새 파일처럼 보였을 뿐, 원래 있던 파일이다.
        XCTAssertEqual(read(".env"), "SECRET")

        await session.undoRevert()
        XCTAssertEqual(read("a.txt"), "2\n")
        XCTAssertNil(read("gone.txt"))
        XCTAssertEqual(read("new/deep/n.txt"), "n\n")
        XCTAssertNil(session.record.undo)
        await session.revert(["a.txt"], to: session.record.baseTree!)
        XCTAssertEqual(read("a.txt"), "1\n")
        XCTAssertEqual(read("new/deep/n.txt"), "n\n")
        XCTAssertTrue(session.record.notes?.last?.contains("a.txt") == true)
    }

    @MainActor func testEditorKeepsBuffersAndNeverOverwritesNewerFile() throws {
        try write("a.sh", "one\r\n")
        let path = project.path + "/a.sh", link = project.path + "/link.sh"
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        let session = Session(record: SessionRecord(agent: .claude, folder: project.path, mode: "manual"), storage: temp.appendingPathComponent("store"), save: {})
        session.editor.edit(link, text: "two\r\n", disk: "one\r\n")
        XCTAssertTrue(session.saveFile(link))
        XCTAssertEqual(EditorStore.read(path), "two\r\n")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: path))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link))
        XCTAssertEqual(session.record.notes, ["편집기에서 직접 수정함: link.sh"])

        session.editor.edit(path, text: "mine", disk: "two\r\n")
        try write("a.sh", "agent")
        XCTAssertFalse(session.saveFile(path))
        XCTAssertEqual(EditorStore.read(path), "agent")
        XCTAssertNotNil(session.editor.buffers[path])
        XCTAssertTrue(session.saveFile(path, overwrite: true))
        XCTAssertEqual(EditorStore.read(path), "mine")
        session.editor.edit(path, text: "x", disk: "mine"); session.editor.edit(path, text: "mine", disk: "mine")
        XCTAssertTrue(session.editor.buffers.isEmpty)
        XCTAssertEqual(CodeEditor.Coordinator.indentUnit("a {\n  b\n}"), "  ")
    }

    func testImagesAreCopiedAndShrunk() throws {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3000, pixelsHigh: 1500, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let big = project.appendingPathComponent("큰 그림.png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: big)
        let store = temp.appendingPathComponent("store/attachments/x")
        let image = try XCTUnwrap(Attachments.make(from: big, storage: store))
        XCTAssertTrue(image.isImage && image.url.path.hasPrefix(store.path))
        XCTAssertEqual(NSBitmapImageRep(data: try Data(contentsOf: image.url))?.pixelsWide, 2000)
        XCTAssertEqual(Attachments.mediaType(image.url), "image/png")
        try write("note.txt", "x")
        XCTAssertEqual(Attachments.make(from: project.appendingPathComponent("note.txt"), storage: store)?.isImage, false)
        XCTAssertNil(Attachments.make(from: project.appendingPathComponent("none.txt"), storage: store))
        let board = NSPasteboard(name: .init("agentdesk-test"))
        board.clearContents(); board.setData(try Data(contentsOf: image.url), forType: .png)
        XCTAssertEqual(Attachments.read(board, storage: store).count, 1)
        board.clearContents(); board.setString("글자", forType: .string)
        XCTAssertEqual(Attachments.read(board, storage: store).count, 0)
    }

    private func shell(_ script: String) throws -> String {
        let result = ShellEnvironment.run("/bin/sh", ["-c", "exec 2>&1\n" + script], environment: ShellEnvironment.environment, directory: project, timeout: 30)
        XCTAssertEqual(result.status, 0, result.output)
        return result.output
    }
    private func makeRepository() throws {
        _ = try shell("git init -q -b main && git config user.name t && git config user.email t@example.invalid && git config commit.gpgsign false && mkdir -p src && echo 1 > src/a.txt && echo 1 > other.txt && echo 1 > del.txt && git add -A && git commit -qm first && git init -q --bare ../remote.git && git remote add origin ../remote.git && git push -q origin main")
    }

    func testCommitOnlySelectedFilesThenPush() async throws {
        try makeRepository()
        _ = try shell("echo 2 > src/a.txt; echo 2 > other.txt; git add other.txt; rm del.txt; echo n > 'src/새 [1].txt'")
        let git = Git(folder: project.appendingPathComponent("src"))
        var state = try await git.state()
        XCTAssertEqual(state.prefix, "src/")
        XCTAssertEqual(state.branch, "main")
        XCTAssertEqual(state.defaultBranch, "main")
        XCTAssertEqual(state.unpushed, 0)
        XCTAssertEqual(Set(state.files.map { $0.status + $0.path }), ["Msrc/a.txt", "Mother.txt", "Ddel.txt", "Asrc/새 [1].txt"])
        let summary = try await git.commit(["src/a.txt", "del.txt", "src/새 [1].txt"], message: "둘째\n\n본문", newBranch: "feature/x", root: state.root)
        XCTAssertTrue(summary.hasSuffix("둘째"))
        state = try await git.state()
        XCTAssertEqual(state.branch, "feature/x")
        XCTAssertEqual(state.unpushed, 1)
        XCTAssertEqual(state.files.map(\.path), ["other.txt"])
        // 사용자가 스테이징해 둔 파일은 커밋되지도, 스테이징이 풀리지도 않는다.
        XCTAssertEqual(try shell("git diff --cached --name-only"), "other.txt\n")
        try await git.push(remote: "origin", branch: "feature/x")
        state = try await git.state()
        XCTAssertEqual(state.unpushed, 0)
        XCTAssertEqual(try shell("git -C ../remote.git log -1 --format=%s feature/x"), "둘째\n")
        do { _ = try await git.commit(["other.txt"], message: "x", newBranch: "main", root: state.root); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("main")) }
        XCTAssertEqual(Git.pullRequestURL("Warning\nhttps://github.com/a/b/pull/12\n")?.absoluteString, "https://github.com/a/b/pull/12")
    }

    @MainActor func testWorktreeSessionLifecycle() async throws {
        try makeRepository()
        setenv("AGENTDESK_HOME", temp.appendingPathComponent("home").path, 1)
        defer { unsetenv("AGENTDESK_HOME") }
        let store = Store()
        store.open(folder: project.appendingPathComponent("src"))
        let origin = try XCTUnwrap(store.selected)
        origin.rename("원본")
        origin.record.items = [ChatItem(kind: .assistant, text: "찾을 고등어 문장")]
        XCTAssertTrue(origin.match("고등어")?.contains("고등어") == true)
        XCTAssertNil(origin.match("없는말"))
        do { try await store.newWorktree(from: origin, branch: "bad name"); XCTFail() } catch {}
        try await store.newWorktree(from: origin, branch: "feature/y")
        let session = try XCTUnwrap(store.selected)
        let worktree = try XCTUnwrap(session.record.worktree)
        XCTAssertNotEqual(session.id, origin.id)
        XCTAssertTrue(session.record.folder.hasSuffix("/feature-y/src"), session.record.folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.record.folder + "/a.txt"))
        let extra = worktree.path + "/new.txt"
        try "x".write(toFile: extra, atomically: true, encoding: .utf8)
        do { try await store.removeWorktree(worktree); XCTFail("변경이 있으면 지우지 않아야 한다") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: extra))
        try FileManager.default.removeItem(atPath: extra)
        try await store.removeWorktree(worktree)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
        XCTAssertEqual(session.record.folder, origin.record.folder)
        XCTAssertNil(session.record.worktree)
        XCTAssertTrue(try shell("git branch --list feature/y").contains("feature/y"))
    }

    func testDiffCommentsLinkToLinesAndJoinPrompt() throws {
        let patch = "@@ -1,2 +1,2 @@\n keep\n-old\n+new<b>"
        let comment = LineComment(path: "a.txt", line: 2, removed: false, code: "new<b>", text: "왜 <i>?")
        let html = CodeHTML.diff(patch, path: "a.txt", comments: [comment])
        XCTAssertTrue(html.contains("href='agentdesk-comment:o2'") && html.contains("href='agentdesk-comment:n2'"))
        XCTAssertTrue(html.contains("왜 &lt;i&gt;?"))
        let target = try XCTUnwrap(CodeHTML.commentTarget(URL(string: "agentdesk-comment:o12")!))
        XCTAssertTrue(target.removed && target.line == 12)
        XCTAssertNil(CodeHTML.commentTarget(URL(string: "https://a.b/n1")!))
        XCTAssertEqual(LineComment.prompt([comment], "고쳐줘"), "a.txt:2  `new<b>`\n→ 왜 <i>?\n\n고쳐줘")
    }

    func testClaudeUsageEvents() {
        let backend = ClaudeBackend(directory: project, resumeID: nil)
        var log: [String] = []
        backend.onEvent = { event in
            switch event {
            case .context(let n): log.append("context \(n)")
            case .usage(let window, let cost): log.append("usage \(window ?? 0) \(cost)")
            case .limits(let list): log.append("limits \(list.map(\.utilization))")
            default: break
            }
        }
        backend.handle(#"{"type":"assistant","message":{"model":"claude-x","content":[],"usage":{"input_tokens":2,"cache_read_input_tokens":100,"output_tokens":8}}}"#)
        backend.handle(#"{"type":"assistant","parent_tool_use_id":"t","message":{"model":"claude-y","content":[],"usage":{"input_tokens":9}}}"#)
        backend.handle(#"{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.16,"resetsAt":1798738800},"seven_day":{"utilization":0.02}}}}"#)
        backend.handle(#"{"type":"result","subtype":"success","modelUsage":{"claude-y":{"contextWindow":5,"costUSD":0.25},"claude-x[1m]":{"contextWindow":1000,"costUSD":0.5}}}"#)
        XCTAssertEqual(log, ["context 110", "limits [0.16, 0.02]", "usage 1000 0.75"])
    }

    @MainActor func testTerminalRunsInFolderAndEndsWithItsCommand() async throws {
        let session = Session(record: SessionRecord(agent: .claude, folder: project.path, mode: "manual"), storage: temp.appendingPathComponent("store"), save: {})
        session.openTerminal()
        let terminal = try XCTUnwrap(session.terminal)
        func wait(_ condition: () -> Bool) async throws { for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }; XCTAssertTrue(condition()) }
        terminal.view.send(txt: "echo 한글 > t.txt; sh -c 'echo $$ > pid.txt; exec sleep 300'\n")
        try await wait { (try? String(contentsOf: project.appendingPathComponent("pid.txt"), encoding: .utf8))?.hasSuffix("\n") == true && terminal.isBusy }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("t.txt"), encoding: .utf8), "한글\n")
        let pid = Int32(try String(contentsOf: project.appendingPathComponent("pid.txt"), encoding: .utf8).trimmingCharacters(in: .newlines))!
        session.stop()
        try await wait { kill(pid, 0) != 0 }
        XCTAssertNil(session.terminal)
    }

    /// 설정을 바꾸는 테스트가 실제 설정에 남지 않게 한다.
    private func withPreferences(_ values: [String: Any]) -> () -> Void {
        let name = "agentdesk-test-\(UUID().uuidString)", old = Preferences.defaults
        Preferences.defaults = UserDefaults(suiteName: name)!
        values.forEach { Preferences.defaults.set($1, forKey: $0) }
        return { Preferences.defaults.removePersistentDomain(forName: name); Preferences.defaults = old }
    }

    func testTranscriptGroupsToolsAndFindsFinalAnswer() {
        func tool(_ name: String) -> ChatItem { ChatItem(kind: .tool, tool: ToolCall(id: UUID().uuidString, name: name, title: "", detail: "", output: "", status: .done), agent: .claude) }
        let items = [ChatItem(kind: .user, text: "a"), ChatItem(kind: .assistant, text: "먼저", agent: .claude), tool("Read"), tool("Bash"), tool("Bash"),
                     ChatItem(kind: .assistant, text: "끝", agent: .claude), tool(ToolCall.shellName), tool(ToolCall.shellName)]
        XCTAssertEqual(TranscriptRow.rows(items).map(\.range), [0..<1, 1..<2, 2..<5, 5..<6, 6..<7, 7..<8])
        XCTAssertEqual(ToolGroup.summary(items[2..<5].compactMap(\.tool)), "읽기 1 · 실행 2")
        XCTAssertFalse(TranscriptRow.endsAnswer(items, 1, running: false))
        XCTAssertTrue(TranscriptRow.endsAnswer(items, 5, running: true))
        XCTAssertFalse(TranscriptRow.endsAnswer(Array(items.prefix(6)), 5, running: true))
    }

    func testAnswerTableWidthsAndCodeColors() {
        XCTAssertEqual(TableLayout.widths(ideal: [50, 100], available: 400), [50, 100])
        XCTAssertEqual(TableLayout.widths(ideal: [900, 50, 700], available: 450), [200, 50, 200])
        XCTAssertEqual(ComposerBar.rows([20, 40, 100, 80, 90], spacing: 10, available: 400), [[0, 1, 2, 3, 4]])
        XCTAssertEqual(ComposerBar.rows([20, 40, 100, 80, 90], spacing: 10, available: 200), [[0, 1, 2], [3, 4]])
        XCTAssertTrue(MarkdownView.isHeading(.paragraph("**설정**")))
        XCTAssertFalse(MarkdownView.isHeading(.paragraph("**가** 그리고 **나**")))
        let code = "const a = 1 // 설명"
        XCTAssertEqual(String(CodeBlock.colored(code, language: "javascript").characters), code)
        XCTAssertGreaterThan(CodeBlock.colored(code, language: "javascript").runs.count, 3)
    }

    func testPreferencesDefaultsAndOptions() {
        let restore = withPreferences([:]); defer { restore() }
        XCTAssertEqual(Preferences.agent, .claude)
        XCTAssertEqual(Preferences.mode(.claude), "manual")
        XCTAssertEqual(Preferences.instructions, "")
        XCTAssertEqual(ClaudeBackend.options(), [])
        XCTAssertTrue(Preferences.notifies && Preferences.notifiesApproval && !Preferences.sendsWithCommand)
        let d = Preferences.defaults
        d.set("  한국어로 답한다\n", forKey: Preferences.Key.instructions)
        XCTAssertEqual(Preferences.instructions, "한국어로 답한다")
        d.set(false, forKey: Preferences.Key.usesInstructions)
        XCTAssertEqual(Preferences.instructions, "")
        d.set("bogus", forKey: Preferences.Key.mode(.claude))
        XCTAssertEqual(Preferences.mode(.claude), "manual")
        d.set("max", forKey: Preferences.Key.effort(.claude))
        d.set("Bash(git status)\n\n Read ", forKey: Preferences.Key.allowed)
        XCTAssertEqual(ClaudeBackend.options(), ["--effort", "max", "--allowedTools=Bash(git status),Read"])
        d.set("high", forKey: Preferences.Key.effort(.codex))
        XCTAssertTrue(CodexBackend.arguments(model: "", mode: "read-only", directory: "/p", threadID: nil).contains("model_reasoning_effort=\"high\""))
        d.set("fable", forKey: Preferences.Key.models(.claude))
        XCTAssertEqual(AgentKind.claude.models.last?.id, "fable")
        d.set("/no/such/folder", forKey: Preferences.Key.folder)
        XCTAssertNil(Preferences.startFolder)
        d.set("네이버", forKey: Preferences.Key.search)
        XCTAssertEqual(BrowserModel.url(from: "a b")?.absoluteString, "https://search.naver.com/search.naver?query=a%20b")
        d.set(500.0, forKey: Preferences.Key.codeFont)
        XCTAssertEqual(Preferences.codeFont, 28)
    }

    @MainActor func testCommonInstructionsAreSentOnceAndAgainWhenChanged() async throws {
        let restore = withPreferences([Preferences.Key.instructions: "규칙1"]); defer { restore() }
        let session = Session(record: SessionRecord(agent: .codex, folder: project.path, mode: "read-only"), storage: temp.appendingPathComponent("store"), save: {})
        let fake = FakeBackend()
        session.backends[.codex] = fake
        func ask(_ text: String, error: String? = nil) async throws -> String {
            let count = fake.sent.count
            session.draft = text; session.submit()
            for _ in 0..<100 where fake.sent.count == count { try await Task.sleep(for: .milliseconds(50)) }
            session.handle(.sessionID("t1")); session.handle(.turnEnd(error: error))
            return fake.sent.last!.text
        }
        var sent = try await ask("하나"); XCTAssertTrue(sent.contains("규칙1") && sent.hasSuffix("하나"))
        XCTAssertEqual(session.record.items.first?.text, "하나", "대화에는 내가 쓴 말만 보인다")
        sent = try await ask("둘"); XCTAssertEqual(sent, "둘")
        Preferences.defaults.set("규칙2", forKey: Preferences.Key.instructions)
        sent = try await ask("/x"); XCTAssertEqual(sent, "/x")
        sent = try await ask("셋", error: "실패"); XCTAssertTrue(sent.contains("규칙2") && sent.contains("대체"))
        sent = try await ask("넷"); XCTAssertTrue(sent.contains("규칙2"), "실패한 요청은 다시 전달한다")
        session.handle(.compacted)
        sent = try await ask("다섯"); XCTAssertTrue(sent.contains("규칙2"))
        Preferences.defaults.set(false, forKey: Preferences.Key.usesInstructions)
        sent = try await ask("여섯"); XCTAssertTrue(sent.contains("더 이상 적용하지 않습니다"))
        sent = try await ask("일곱"); XCTAssertEqual(sent, "일곱")
    }

    func testAccountStatusParsing() {
        func parse(_ account: Account, _ text: String, _ code: Int32 = 0) -> Account.Status { Account.parse(account, text, code: code) }
        XCTAssertEqual(parse(.claude, #"{"loggedIn":true,"email":"a@example.invalid","subscriptionType":"pro"}"#), .loggedIn(user: "a@example.invalid", detail: "Pro 구독"))
        XCTAssertEqual(parse(.claude, #"{"loggedIn":false,"authMethod":"none"}"#, 1), .loggedOut)
        XCTAssertEqual(parse(.codex, "Not logged in", 1), .loggedOut)
        XCTAssertEqual(parse(.codex, "WARN x\nLogged in using ChatGPT"), .loggedIn(user: nil, detail: "Logged in using ChatGPT"))
        XCTAssertEqual(parse(.codex, "Logged in using an API key - sk-proj-***ABCDE"), .loggedIn(user: nil, detail: "Logged in using an API key"))
        XCTAssertEqual(parse(.github, #"{"hosts":{"github.com":[{"active":false,"login":"b","state":"success"},{"active":true,"login":"a","state":"success"}]}}"#), .loggedIn(user: "a", detail: "github.com"))
        XCTAssertEqual(parse(.github, #"{"hosts":{}}"#, 1), .loggedOut)
        for (account, text) in [(Account.claude, ""), (.codex, "boom"), (.github, "unknown flag: --json"), (.github, #"{"hosts":{"github.com":[{"active":true,"login":"a","state":"error"}]}}"#)] {
            guard case .unknown = parse(account, text, 1) else { XCTFail("\(account) \(text)"); continue }
        }
        for good in ["a/b", "https://github.com/a-b/c.d", "a/b.git"] { XCTAssertTrue(Git.isRepositoryName(good), good) }
        for bad in ["a", "--x/y", "a/b/c", "https://evil.example/a/b", "a/b c"] { XCTAssertFalse(Git.isRepositoryName(bad), bad) }
    }

    @MainActor func testWebTabs() throws {
        let session = Session(record: SessionRecord(agent: .claude, folder: project.path, mode: "manual"), storage: temp.appendingPathComponent("store"), save: {})
        try write("a.html", "<title>A</title>"); try write("b.html", "<title>B</title>")
        let a = project.appendingPathComponent("a.html"), b = project.appendingPathComponent("b.html")
        session.browse(a)
        XCTAssertEqual(session.pages.count, 1, "빈 탭을 먼저 쓴다")
        session.browse(b)
        XCTAssertEqual(session.pages.map(\.url), [a, b])
        XCTAssertTrue(session.browser === session.pages[1])
        session.browse(a)
        XCTAssertEqual(session.pages.count, 2, "이미 열린 주소는 그 탭으로 간다")
        XCTAssertTrue(session.browser === session.pages[0])
        session.closePage(session.browser)
        XCTAssertEqual(session.browser.url, b)
        session.closePage(session.browser)
        XCTAssertEqual(session.pages.count, 1)
        XCTAssertFalse(session.browser.hasPage)
    }

    @MainActor func testCommandTerminalReportsResult() async throws {
        for (command, expected) in [("read x; test \"$x\" = yes", true), ("exit 3", false)] {
            let terminal = TerminalModel(folder: project, command: command) { _ in }
            terminal.view.send(txt: "yes\n")
            for _ in 0..<100 where !terminal.exited { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(terminal.exited)
            XCTAssertEqual(terminal.succeeded, expected, command)
        }
    }

    private final class FakeBackend: AgentBackend {
        var onEvent: ((AgentEvent) -> Void)?
        var sent: [AgentMessage] = []
        func send(_ message: AgentMessage, model: String, mode: String) { sent.append(message) }
        func steer(_ message: AgentMessage) -> Bool { false }
        func respond(to request: ApprovalRequest, _ decision: ApprovalDecision) {}
        func interrupt() {}
        func stop() {}
    }

    @MainActor func testQueuedInstructionsAreSentAfterTurnAndReturnedOnFailure() async throws {
        let session = Session(record: SessionRecord(agent: .codex, folder: project.path, mode: "read-only"), storage: temp.appendingPathComponent("store"), save: {})
        let fake = FakeBackend()
        fake.onEvent = { event in MainActor.assumeIsolated { session.handle(event) } }
        session.backends[.codex] = fake
        func submit(_ text: String) { session.draft = text; session.submit() }
        func waitSent(_ count: Int) async throws { for _ in 0..<100 where fake.sent.count < count { try await Task.sleep(for: .milliseconds(50)) }; XCTAssertEqual(fake.sent.count, count) }
        func waitIdle() async throws { for _ in 0..<100 where session.isRunning { try await Task.sleep(for: .milliseconds(50)) } }
        submit("하나"); try await waitSent(1)
        submit("둘"); submit("셋"); submit("!ls")
        XCTAssertEqual(session.draft, "!ls")
        session.draft = ""
        XCTAssertEqual(session.record.items.filter { $0.pending == true }.count, 2)
        fake.onEvent?(.turnEnd(error: nil)); try await waitSent(2)
        XCTAssertTrue(fake.sent[1].text.hasSuffix("둘\n\n셋"))
        XCTAssertFalse(session.record.items.contains { $0.pending == true })
        submit("넷"); fake.onEvent?(.turnEnd(error: "실패")); try await waitIdle()
        XCTAssertEqual(session.draft, "넷")
        XCTAssertEqual(fake.sent.count, 2)
    }

    /// 설치되지 않은 Codex 대신, 문서화된 이벤트를 내보내는 가짜 실행 파일로 확인한다.
    @MainActor func testCodexTurn() async throws {
        let fake = temp.appendingPathComponent("codex")
        try """
        #!/bin/sh
        prompt=$(cat)
        echo '{"type":"thread.started","thread_id":"t1"}'
        echo '{"type":"item.started","item":{"id":"item_0","type":"command_execution","command":"ls","status":"in_progress"}}'
        echo '{"type":"item.completed","item":{"id":"item_0","type":"command_execution","command":"ls","aggregated_output":"a","exit_code":0,"status":"completed"}}'
        echo '{"type":"item.completed","item":{"id":"item_1","type":"file_change","changes":[{"path":"a.txt","kind":"add"}],"status":"completed"}}'
        echo "{\\"type\\":\\"item.completed\\",\\"item\\":{\\"id\\":\\"item_2\\",\\"type\\":\\"agent_message\\",\\"text\\":\\"$prompt\\"}}"
        printf '{"type":"turn.completed"}'
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let backend = CodexBackend(directory: project, resumeID: nil)
        backend.executableOverride = fake.path
        var log: [String] = []
        let done = expectation(description: "turn")
        backend.onEvent = { event in
            switch event {
            case .sessionID(let id): log.append("id \(id)")
            case .toolStart(let call): log.append("start \(call.name)")
            case .toolEnd(_, let output, let failed): log.append("end \(output) \(failed)")
            case .text(let text): log.append(text)
            case .turnEnd(let error): XCTAssertNil(error); done.fulfill()
            default: break
            }
        }
        backend.send(AgentMessage(text: "안녕"), model: "", mode: "workspace-write")
        await fulfillment(of: [done], timeout: 10)
        XCTAssertEqual(log, ["id t1", "start Bash", "end a false", "start Edit", "end  false", "안녕"])
        XCTAssertEqual(CodexBackend.arguments(model: "", mode: "read-only", directory: "/p", threadID: "t1").suffix(3), ["resume", "t1", "-"])
    }
}
