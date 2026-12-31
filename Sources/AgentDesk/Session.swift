import Foundation
import SwiftUI
import WebKit

struct SessionRecord: Codable, Identifiable {
    var id = UUID()
    var agent: AgentKind
    var folder: String
    var title = "새 세션"
    var model = ""
    var mode: String
    var agentSessionID: String?
    var baseTree: String?
    var turnTree: String?
    var updatedAt = Date()
    var items: [ChatItem] = []
    // 아래는 나중에 추가된 필드라 예전 기록도 읽히도록 옵셔널로 둔다.
    /// 현재 에이전트가 이미 알고 있는 items 개수
    var seen: Int?
    /// 지금 쓰지 않는 에이전트의 상태
    var parked: [String: AgentState]?
    /// 떠난 폴더의 기준 스냅샷. 돌아오면 이어서 비교한다.
    var folderBases: [String: String]?
    /// 닫은 시각. nil이면 사용 중인 세션이다.
    var closedAt: Date?
    /// 에이전트에게 아직 알리지 않은, 사용자가 앱에서 직접 한 일
    var notes: [String]?
    /// 마지막 되돌리기를 취소하기 위한 상태
    var undo: Undo?

    /// 에이전트별로 마지막에 전달한 공통 프롬프트
    var sentInstructions: [String: String]?
    /// 에이전트별 사용량
    var usage: [String: Usage]?
    /// 이 세션을 위해 만든 worktree
    var worktree: Worktree?

    struct Undo: Codable, Equatable { var tree: String; var paths: [String] }

    /// 폴더별로 아직 필요한 스냅샷
    var snapshots: [String: [String]] {
        var result = (folderBases ?? [:]).mapValues { [$0] }
        result[folder] = [baseTree, turnTree, undo?.tree].compactMap { $0 }
        for item in items {
            if let tree = item.tree, let folder = item.treeFolder { result[folder, default: []].append(tree) }
        }
        return result
    }
    var agentSessions: [(agent: AgentKind, id: String)] {
        var result = (parked ?? [:]).compactMap { key, state in
            AgentKind(rawValue: key).flatMap { kind in state.sessionID.map { (agent: kind, id: $0) } }
        }
        if let agentSessionID { result.append((agent, agentSessionID)) }
        return result
    }

    struct AgentState: Codable, Equatable {
        var model: String
        var mode: String
        var sessionID: String?
        var seen: Int?
    }

    var unseenItems: ArraySlice<ChatItem> {
        guard agentSessionID != nil else { return items[...] }
        return items.dropFirst(seen ?? items.count)
    }

    mutating func switchAgent(to next: AgentKind) {
        guard next != agent else { return }
        var states = parked ?? [:]
        // 예전 기록은 seen이 없다. 그때까지의 대화는 모두 본 것이므로 지금 개수로 고정한다.
        states[agent.rawValue] = AgentState(model: model, mode: mode, sessionID: agentSessionID,
                                            seen: seen ?? (agentSessionID == nil ? 0 : items.count))
        let state = states.removeValue(forKey: next.rawValue)
        agent = next
        model = state?.model ?? Preferences.model(next)
        mode = state?.mode ?? Preferences.mode(next)
        agentSessionID = state?.sessionID
        seen = state?.seen ?? 0
        parked = states
    }
}

enum InspectorTab: String, CaseIterable { case changes = "변경", files = "코드", browser = "웹", terminal = "터미널" }
enum ChangeScope: String, CaseIterable { case session = "세션 전체", turn = "마지막 요청" }

struct OpenFile: Equatable { var path: String; var line: Int? }

@MainActor
final class Session: ObservableObject, Identifiable {
    nonisolated let id: UUID
    @Published var record: SessionRecord
    @Published var isRunning = false
    @Published var approvals: [ApprovalRequest] = []
    @Published var draft = ""

    @Published var tab = InspectorTab.changes {
        // 터미널에서 고친 내용이 바로 보이게 한다.
        didSet { if oldValue == .terminal, tab != .terminal { refreshChanges() } }
    }
    @Published var comments: [LineComment] = []
    @Published private(set) var terminal: TerminalModel?
    @Published var scope = Preferences.scope { didSet { refreshChanges() } }
    @Published var changes: [FileChange] = []
    @Published var selectedChange: String? { didSet { if selectedChange != oldValue { loadPatch() } } }
    @Published var patch: (path: String, text: String)?
    @Published var openFile: OpenFile?
    @Published var trackingFailed = false
    /// 파일 트리와 뷰어가 디스크를 다시 읽도록 하는 신호
    @Published var diskVersion = 0

    var folder: URL { URL(fileURLWithPath: record.folder) }
    /// 웹 탭들과 지금 보이는 탭
    @Published private(set) var pages: [BrowserModel]
    @Published var browser: BrowserModel
    /// 로그인이나 설치가 필요해 요청이 실패한 서비스
    @Published var needsAccount: Account?
    private var tracker: ChangeTracker
    private let storage: URL
    var backends: [AgentKind: AgentBackend] = [:]
    private var shell: LineProcess?
    private var skippedHandoff = false
    private var sentNotes: [String] = []
    /// 요청이 실패하면 되돌릴, 이번 요청 전의 공통 프롬프트
    private var previousInstructions: String?
    private var interrupted = false
    @Published var attachments: [Attachment] = []
    @Published var isReverting = false
    let editor = EditorStore()
    var onNotify: ((_ title: String, _ body: String) -> Void)?
    private var historyIndex: Int?
    var onNewChat: (() -> Void)?
    private let save: () -> Void
    private var streamingID: UUID?
    private var pendingDelta = ""
    private var flushScheduled = false
    private var refreshTask: Task<Void, Never>?
    private var currentTree: String?

    init(record: SessionRecord, storage: URL, save: @escaping () -> Void) {
        id = record.id
        self.record = record
        self.save = save
        self.storage = storage
        let folder = URL(fileURLWithPath: record.folder)
        let page = BrowserModel(folder: folder)
        browser = page
        pages = [page]
        tracker = ChangeTracker(project: folder, sessionID: record.id, storage: storage)
        trackingFailed = ChangeTracker.isTooBroad(folder)
        connect(page)
        if ["새 채팅", "새 대화"].contains(record.title) { self.record.title = "새 세션" } // 이전 버전의 기본 제목
    }

    /// 요청이나 명령을 한 번도 보내지 않은 세션
    var isBlank: Bool { record.worktree == nil && !record.items.contains { $0.kind != .notice } }

    var chatLinks: [URL] { 
        LinkFinder.urls(in: record.items.compactMap {
            $0.kind == .assistant ? $0.text : ["Bash", ToolCall.shellName].contains($0.tool?.name) ? $0.tool?.output : nil
        }).reversed()
    }

    // MARK: 대화

    func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty || !comments.isEmpty, !isReverting, record.closedAt == nil else { return }
        let command = Command.parse(text)
        if isRunning {
            // 작업 중에는 추가 지시만 받는다. 명령은 끝난 뒤에 실행하도록 입력을 남겨 둔다.
            guard case .prompt(let prompt) = command else { NSSound.beep(); return }
            draft = ""
            historyIndex = nil
            enqueue(takeComments(prompt))
            return
        }
        draft = ""
        historyIndex = nil
        switch command {
        case .prompt(let prompt): send(takeComments(prompt), attachments: takeAttachments())
        case .agent(let kind, let prompt):
            if switchAgent(kind), let prompt { send(takeComments(prompt), attachments: takeAttachments()) }
        case .agentList:
            notice(AgentKind.allCases.map { "\($0 == record.agent ? "●" : "○") \($0.executable)  \($0.name)\($0.isInstalled ? "" : " (설치 필요)")" }.joined(separator: "\n"))
        case .model(let name): setModel(name)
        case .cd(let path):
            if let url = Command.directory(path, from: folder) { move(to: url) } else { notice("cd: 폴더를 찾을 수 없습니다: \(path)") }
        case .shell(let command): runShell(command)
        case .newChat: onNewChat?()
        case .help: notice(Command.helpText)
        }
    }

    /// 대화는 그대로 두고 답하는 에이전트만 바꾼다.
    @discardableResult
    func switchAgent(_ kind: AgentKind) -> Bool {
        guard !isRunning, record.closedAt == nil else { return false }
        guard kind.isInstalled else {
            notice("\(kind.name)가 설치되어 있지 않습니다.")
            needsAccount = Account(kind)
            return false
        }
        needsAccount = nil
        guard kind != record.agent else { return true }
        record.switchAgent(to: kind)
        let mode = kind.modes.first { $0.id == record.mode }
        if !record.items.isEmpty { notice("→ \(kind.name) · \(mode.map { "\($0.label) (\($0.hint))" } ?? record.mode)") }
        save()
        return true
    }

    /// 대화를 유지한 채 프로젝트 폴더를 옮긴다. 에이전트는 다음 요청 때 새 폴더에서 이어서 시작한다.
    func move(to target: URL) {
        guard !isRunning, target.resolvingSymlinksInPath().path != folder.resolvingSymlinksInPath().path else { return }
        refreshTask?.cancel()
        backends.values.forEach { $0.stop() }
        backends = [:]
        tracker.removeIndex()
        var bases = record.folderBases ?? [:]
        bases[record.folder] = record.baseTree
        record.folder = target.path
        record.baseTree = bases.removeValue(forKey: target.path)
        record.folderBases = bases
        record.turnTree = nil
        pages.forEach { $0.folder = target }
        tracker = ChangeTracker(project: target, sessionID: id, storage: storage)
        trackingFailed = ChangeTracker.isTooBroad(target)
        currentTree = nil
        changes = []
        selectedChange = nil
        patch = nil
        openFile = nil
        comments = []
        // 실행 중인 명령이 있으면 그대로 두고, 놀고 있으면 새 폴더에서 다시 연다.
        if terminal?.isBusy != true { terminal?.terminate(); terminal = nil }
        record.undo = nil
        if !record.items.isEmpty { notice("→ \((target.path as NSString).abbreviatingWithTildeInPath)") }
        refreshChanges()
        save()
    }

    private func setModel(_ name: String?) {
        guard let name else {
            let choices = record.agent.models.map { $0.id.isEmpty ? "default" : $0.id }.joined(separator: ", ")
            notice("현재 모델: \(record.model.isEmpty ? "default" : record.model)\n사용법: /model 이름  (\(choices) 또는 전체 모델 이름)")
            return
        }
        record.model = name == "default" ? "" : name
        notice("모델: \(name)")
        save()
    }

    /// 터미널의 ↑/↓처럼 이전 입력을 불러온다. 처리했으면 true.
    func recallHistory(_ step: Int) -> Bool {
        let history = record.items.compactMap { item -> String? in
            if item.kind == .user { return item.text }
            return item.tool?.name == ToolCall.shellName ? "!" + (item.tool?.title ?? "") : nil
        }
        guard !history.isEmpty, historyIndex != nil || draft.isEmpty else { return false }
        if let index = historyIndex, draft != history[index] { historyIndex = nil; return false }
        let next = (historyIndex ?? history.count) + step
        if next >= history.count { historyIndex = nil; draft = ""; return step > 0 }
        historyIndex = max(0, next)
        draft = history[max(0, next)]
        return true
    }

    private func notice(_ text: String) { append(ChatItem(kind: .notice, text: text)) }

    /// 폴더에 변화가 생기기 전에 기준 스냅샷부터 남기고 작업을 시작한다.
    private func begin(_ item: ChatItem, title: String, work: @escaping @MainActor () -> Void) {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            append(ChatItem(kind: .error, text: "프로젝트 폴더가 없습니다: \(folder.path)"))
            return
        }
        isRunning = true
        needsAccount = nil
        interrupted = false
        append(item)
        if record.title == "새 세션" { record.title = String(title.components(separatedBy: "\n")[0].prefix(40)) }
        record.updatedAt = Date()
        save()
        Task {
            let tree = await tracker.snapshot()
            trackingFailed = tree == nil
            record.turnTree = tree
            if record.baseTree == nil { record.baseTree = tree }
            if let tree, let index = record.items.lastIndex(where: { $0.id == item.id }) {
                record.items[index].tree = tree
                record.items[index].treeFolder = record.folder
            }
            if isRunning { work() }
        }
    }

    private func send(_ text: String, attachments: [Attachment] = []) {
        let unseen = Array(record.unseenItems)
        // 앞에 맥락을 붙이면 에이전트의 /명령이 동작하지 않으므로 다음 요청 때 넘긴다.
        let isCommand = text.hasPrefix("/")
        skippedHandoff = isCommand && !unseen.isEmpty
        var prompt = text
        previousInstructions = record.sentInstructions?[record.agent.rawValue]
        if !isCommand {
            sentNotes = record.notes ?? []
            record.notes = nil
            let key = record.agent.rawValue, current = Preferences.instructions
            previousInstructions = record.agentSessionID == nil ? nil : record.sentInstructions?[key]
            prompt = Instructions.preamble(current, known: previousInstructions) + Handoff.prompt(text, unseen: unseen, notes: sentNotes)
            record.sentInstructions = (record.sentInstructions ?? [:]).merging([key: current]) { $1 }
        }
        let item = ChatItem(kind: .user, text: text, attachments: attachments.isEmpty ? nil : attachments.map(\.url.path))
        let message = Self.message(id: item.id, prompt, attachments: item.attachments)
        Notifier.shared.requestPermission()
        begin(item, title: text.isEmpty ? attachments.first?.name ?? "첨부" : text) { [self] in
            backend(for: record.agent).send(message, model: record.model, mode: record.mode)
        }
    }

    private static func message(id: UUID, _ text: String, attachments: [String]?) -> AgentMessage {
        guard let attachments else { return AgentMessage(id: id, text: text) }
        let list = attachments.map { "- \($0)" }.joined(separator: "\n")
        return AgentMessage(id: id, text: (text.isEmpty ? "" : text + "\n\n") + "첨부:\n" + list,
                            images: attachments.filter { Attachments.isImage($0) && $0.contains("/attachments/") }.map { URL(fileURLWithPath: $0) })
    }

    // MARK: 첨부

    var attachmentFolder: URL { storage.appendingPathComponent("attachments/\(id.uuidString)") }

    func attach(_ items: [Attachment]) {
        for item in items where !attachments.contains(where: { $0.url == item.url }) { attachments.append(item) }
    }
    func attach(files: [URL]) { attach(files.compactMap { Attachments.make(from: $0, storage: attachmentFolder) }) }
    func detach(_ item: Attachment) {
        attachments.removeAll { $0.id == item.id }
        if item.isImage { try? FileManager.default.removeItem(at: item.url) }
    }
    private func takeAttachments() -> [Attachment] {
        defer { attachments = [] }
        return attachments
    }

    // MARK: 작업 중 추가 지시

    private func enqueue(_ text: String) {
        let files = takeAttachments().map(\.url.path)
        var item = ChatItem(kind: .user, text: text, attachments: files.isEmpty ? nil : files)
        item.pending = true
        append(item)
        // 받아 주지 않는 에이전트(Codex)나 셸 실행 중이면 끝난 뒤 sendPending()이 보낸다.
        if shell == nil { _ = backends[record.agent]?.steer(Self.message(id: item.id, text, attachments: item.attachments)) }
    }

    /// 대기 중인 지시를 모아 다음 요청으로 보낸다.
    @discardableResult
    private func sendPending() -> Bool {
        let waiting = record.items.filter { $0.pending == true }
        guard !waiting.isEmpty, !isRunning else { return false }
        record.items.removeAll { $0.pending == true }
        let files = waiting.flatMap { $0.attachments ?? [] }.map {
            Attachment(url: URL(fileURLWithPath: $0), isImage: Attachments.isImage($0), name: ($0 as NSString).lastPathComponent)
        }
        send(waiting.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n"), attachments: files)
        return true
    }

    private func returnPendingToDraft() {
        let waiting = record.items.filter { $0.pending == true }
        guard !waiting.isEmpty else { return }
        record.items.removeAll { $0.pending == true }
        draft = (waiting.map(\.text) + [draft]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        attach(waiting.flatMap { $0.attachments ?? [] }.map {
            Attachment(url: URL(fileURLWithPath: $0), isImage: Attachments.isImage($0), name: ($0 as NSString).lastPathComponent)
        })
    }

    // MARK: 되돌리기

    var canRevert: Bool { !isRunning && !isReverting && record.closedAt == nil }
    /// 변경 탭에서 비교 기준으로 쓰는 상태
    var comparisonTree: String? { scope == .session ? record.baseTree : record.turnTree }

    func revertTree(for item: ChatItem) -> String? { item.treeFolder == record.folder ? item.tree : nil }

    /// 파일을 이전 상태로 돌린다. 직전 상태를 남겨 두어 취소할 수 있다.
    func revert(_ paths: [String]?, to tree: String, isUndo: Bool = false) async {
        guard canRevert else { return }
        isReverting = true
        defer { isReverting = false }
        guard let now = await tracker.snapshot() else { notice("파일 상태를 저장하지 못해 되돌리지 않았습니다."); return }
        let result = await tracker.restore(paths, from: now, to: tree)
        guard !result.restored.isEmpty || !result.failed.isEmpty else { notice("되돌릴 변경이 없습니다"); return }
        if !result.restored.isEmpty {
            record.undo = isUndo ? nil : .init(tree: now, paths: result.restored)
            let names = result.restored.prefix(5).joined(separator: ", ") + (result.restored.count > 5 ? " 외 \(result.restored.count - 5)개" : "")
            notice((isUndo ? "↪ 되돌리기를 취소했습니다: " : "↩ 되돌렸습니다: ") + names)
            addNote((isUndo ? "파일 되돌리기를 취소함: " : "파일을 이전 상태로 되돌림: ") + result.restored.prefix(50).joined(separator: ", "))
        }
        if !result.failed.isEmpty { append(ChatItem(kind: .error, text: "되돌리지 못한 파일: " + result.failed.joined(separator: ", "))) }
        refreshChanges()
        save()
    }

    func undoRevert() async {
        guard let undo = record.undo else { return }
        await revert(undo.paths, to: undo.tree, isUndo: true)
    }

    private func addNote(_ note: String) {
        var notes = (record.notes ?? []).filter { $0 != note }
        notes.append(note)
        record.notes = Array(notes.suffix(20))
    }

    // MARK: 줄 코멘트·터미널·git

    /// 에이전트의 /명령에는 붙이지 않고 다음 요청까지 남겨 둔다.
    private func takeComments(_ text: String) -> String {
        guard !comments.isEmpty, !text.hasPrefix("/") else { return text }
        defer { comments = [] }
        return LineComment.prompt(comments, text)
    }

    func compact() { if !isRunning, record.closedAt == nil { send("/compact") } }

    func openTerminal(restart: Bool = false) {
        guard record.closedAt == nil, restart || terminal == nil else { return }
        terminal?.terminate()
        terminal = TerminalModel(folder: folder) { [weak self] in self?.open($0) }
    }

    func quote(_ text: String) {
        draft += (draft.isEmpty ? "" : "\n") + "```\n" + text.trimmingCharacters(in: .newlines) + "\n```\n"
    }

    /// 사용자가 앱에서 커밋·푸시한 사실을 대화에 남기고 에이전트에게도 알린다.
    func recordGit(_ text: String) {
        notice("✓ " + text)
        addNote(text)
        refreshChanges()
        save()
    }

    func rename(_ title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        record.title = title
        save()
    }

    /// 제목·폴더·대화에서 찾는다. 대화에서 찾았으면 그 부분을, 없으면 nil을 돌려준다.
    func match(_ query: String) -> String? {
        if record.title.localizedCaseInsensitiveContains(query) || record.folder.localizedCaseInsensitiveContains(query) { return record.folder }
        for item in record.items.reversed() {
            for text in [item.text, item.tool?.title ?? ""] {
                guard let range = text.range(of: query, options: .caseInsensitive) else { continue }
                let start = text.index(range.lowerBound, offsetBy: -15, limitedBy: text.startIndex) ?? text.startIndex
                return (start == text.startIndex ? "" : "…") + text[start...].prefix(80).replacingOccurrences(of: "\n", with: " ")
            }
        }
        return nil
    }

    var usage: Usage? { record.usage?[record.agent.rawValue] }
    private func updateUsage(_ change: (inout Usage) -> Void) {
        var value = usage ?? Usage()
        change(&value)
        record.usage = (record.usage ?? [:]).merging([record.agent.rawValue: value]) { $1 }
    }

    // MARK: 직접 편집

    /// 저장했으면 true. 그사이 디스크의 파일이 바뀌었다면 덮어쓰지 않는다.
    @discardableResult
    func saveFile(_ path: String, overwrite: Bool = false) -> Bool {
        guard editor.buffers[path] != nil else { return true }
        let saved = editor.save(path, overwrite: overwrite)
        if saved, record.closedAt == nil {
            addNote("편집기에서 직접 수정함: " + path.replacingOccurrences(of: folder.path + "/", with: ""))
            save()
        }
        refreshChanges()
        return saved
    }

    private func runShell(_ command: String) {
        let call = ToolCall(id: UUID().uuidString, name: ToolCall.shellName, title: command, detail: "")
        // 셸이 끝난 위치를 받아 `!cd 경로`가 앱에도 반영되게 한다.
        let cwdFile = FileManager.default.temporaryDirectory.appendingPathComponent("agentdesk-cwd-\(call.id)")
        // 심볼릭 링크로 연 폴더도 같은 경로 표기를 유지하도록 먼저 cd 한다.
        let start = "'" + folder.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = "exec 2>&1\ncd \(start)\ntrap 'pwd > \"\(cwdFile.path)\"' EXIT\n" + command
        begin(ChatItem(kind: .tool, tool: call), title: "!" + command) { [self] in
            @MainActor func update(_ change: (inout ToolCall) -> Void) {
                guard let index = record.items.lastIndex(where: { $0.tool?.id == call.id }), var tool = record.items[index].tool else { return }
                change(&tool)
                record.items[index].tool = tool
            }
            @MainActor func finish(_ status: Int32, _ message: String) {
                shell = nil
                isRunning = false
                update {
                    $0.status = status == 0 ? .done : .failed
                    if !message.isEmpty { $0.output += message }
                    if status != 0, message.isEmpty { $0.output += ($0.output.isEmpty ? "" : "\n") + "종료 코드 \(status)" }
                }
                refreshChanges()
                save()
                if let path = try? String(contentsOf: cwdFile, encoding: .utf8).trimmingCharacters(in: .newlines), path.hasPrefix("/") {
                    move(to: URL(fileURLWithPath: path))
                }
                try? FileManager.default.removeItem(at: cwdFile)
                sendPending()
            }
            do {
                let shellPath = ShellEnvironment.environment["SHELL"] ?? "/bin/zsh"
                shell = try LineProcess(executable: shellPath, arguments: ["-c", script], directory: folder, onLine: { line in
                    MainActor.assumeIsolated {
                        let clean = line.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
                        update { $0.output = String(($0.output + ($0.output.isEmpty ? "" : "\n") + clean).suffix(20_000)) }
                    }
                }, onExit: { status, _ in MainActor.assumeIsolated { finish(status, "") } })
                shell?.closeInput()
            } catch { finish(-1, error.localizedDescription) }
        }
    }

    private func backend(for kind: AgentKind) -> AgentBackend {
        if let existing = backends[kind] { return existing }
        let created = kind.makeBackend(directory: folder, resumeID: record.agentSessionID)
        created.onEvent = { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.record.agent == kind else { return }
                self.handle(event)
            }
        }
        backends[kind] = created
        return created
    }

    func interrupt() {
        guard isRunning else { return }
        interrupted = true
        if let shell { shell.signalGroup(SIGINT); return }
        if let backend = backends[record.agent] { backend.interrupt() } else { isRunning = false }
        approvals = []
        notice("중단했습니다")
    }

    func respond(_ request: ApprovalRequest, _ decision: ApprovalDecision) {
        approvals.removeAll { $0.id == request.id }
        backends[record.agent]?.respond(to: request, decision)
    }

    func stop() {
        terminal?.terminate()
        terminal = nil
        shell?.signalGroup(SIGTERM)
        shell = nil
        backends.values.forEach { $0.stop() }
        backends = [:]
        isRunning = false
        approvals = []
        failUnfinishedTools()
        returnPendingToDraft()
    }

    private func failUnfinishedTools() {
        for index in record.items.indices where record.items[index].tool?.status == .running {
            record.items[index].tool?.status = .failed
        }
    }

    private func append(_ item: ChatItem) { record.items.append(item) }

    func handle(_ event: AgentEvent) {
        if case .textDelta(let delta) = event {
            pendingDelta += delta
            guard !flushScheduled else { return }
            flushScheduled = true
            Task { try? await Task.sleep(for: .milliseconds(60)); flushScheduled = false; flushDelta() }
            return
        }
        flushDelta()
        switch event {
        case .textDelta: break
        case .textStart:
            streamingID = nil
        case .sessionID(let id):
            record.agentSessionID = id
        case .mode(let mode):
            if record.agent.modes.contains(where: { $0.id == mode }) { record.mode = mode }
        case .text(let text):
            if let id = streamingID, let index = record.items.lastIndex(where: { $0.id == id }) {
                record.items[index].text = text
            } else if !text.isEmpty {
                append(ChatItem(kind: .assistant, text: text, agent: record.agent))
            }
            streamingID = nil
        case .toolStart(let call):
            append(ChatItem(kind: .tool, tool: call, agent: record.agent))
        case .toolEnd(let id, let output, let failed):
            if let index = record.items.lastIndex(where: { $0.tool?.id == id }) {
                record.items[index].tool?.status = failed ? .failed : .done
                record.items[index].tool?.output = output.count > 12_000 ? String(output.prefix(12_000)) + "\n… (생략)" : output
            }
            refreshChanges()
        case .approval(let request):
            approvals.append(request)
            if Preferences.notifiesApproval { onNotify?(request.questions.isEmpty ? "승인이 필요합니다" : "답변이 필요합니다", record.title) }
        case .approvalCancelled(let id):
            approvals.removeAll { $0.id == id }
        case .notice(let text):
            append(ChatItem(kind: .notice, text: text))
        case .context(let tokens):
            updateUsage { $0.context = tokens }
        case .compacted:
            record.sentInstructions?[record.agent.rawValue] = nil
            previousInstructions = nil
        case .usage(let window, let cost):
            updateUsage { $0.window = window ?? $0.window; $0.cost += cost }
        case .limits(let windows):
            UsageLimits.shared.windows = windows
        case .delivered(let id):
            // 읽은 시점의 자리로 옮겨 대화 순서를 맞춘다.
            if let index = record.items.firstIndex(where: { $0.id == id }) {
                var item = record.items.remove(at: index)
                item.pending = nil
                record.items.append(item)
            }
        case .turnEnd(let error):
            isRunning = false
            streamingID = nil
            approvals = []
            failUnfinishedTools()
            if let error, record.items.last?.text != error { append(ChatItem(kind: .error, text: error)) }
            if let error, error.range(of: "log ?in|logged in|401|unauthorized|명령을 찾을 수 없습니다", options: [.regularExpression, .caseInsensitive]) != nil {
                needsAccount = Account(record.agent)
            }
            // 실패했거나 맥락을 넘기지 못했다면 다음 요청 때 다시 넘긴다.
            if error == nil, !skippedHandoff { record.seen = record.items.count }
            if error != nil { record.sentInstructions?[record.agent.rawValue] = previousInstructions }
            if error != nil { record.notes = sentNotes + (record.notes ?? []) }
            sentNotes = []
            record.updatedAt = Date()
            refreshChanges()
            save()
            if error != nil { returnPendingToDraft() } else if sendPending() { return }
            if !interrupted, Preferences.notifies {
                let answer = record.items.last { $0.kind == .assistant }?.text ?? ""
                onNotify?(error == nil ? "작업을 마쳤습니다" : "작업에 실패했습니다", record.title + "\n" + (error ?? answer).prefix(140))
            }
        }
    }

    private func flushDelta() {
        guard !pendingDelta.isEmpty else { return }
        let delta = pendingDelta
        pendingDelta = ""
        if let id = streamingID, let index = record.items.lastIndex(where: { $0.id == id }) {
            record.items[index].text += delta
        } else {
            let item = ChatItem(kind: .assistant, text: delta, agent: record.agent)
            streamingID = item.id
            append(item)
        }
    }

    // MARK: 변경 사항

    func refreshChanges() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            diskVersion += 1
            guard let base = scope == .session ? record.baseTree : record.turnTree,
                  let tree = await tracker.snapshot(), !Task.isCancelled else { return }
            let list = await tracker.changes(from: base, to: tree)
            guard !Task.isCancelled else { return }
            currentTree = tree
            changes = list
            if let selected = selectedChange, list.contains(where: { $0.path == selected }) {
                loadPatch()
            } else {
                patch = nil
                selectedChange = list.first?.path
            }
        }
    }

    private func loadPatch() {
        guard let path = selectedChange, let tree = currentTree,
              let base = scope == .session ? record.baseTree : record.turnTree else { patch = nil; return }
        Task {
            let text = await tracker.patch(for: path, from: base, to: tree)
            if selectedChange == path { patch = (path, text) }
        }
    }

    // MARK: 웹 탭

    private func connect(_ page: BrowserModel) {
        page.onNewPage = { [weak self] configuration in self?.newPage(configuration) ?? BrowserModel(folder: URL(fileURLWithPath: "/"), configuration: configuration) }
        page.onClose = { [weak self, weak page] in if let page { self?.closePage(page) } }
    }

    @discardableResult
    func newPage(_ configuration: WKWebViewConfiguration? = nil) -> BrowserModel {
        let page = BrowserModel(folder: folder, configuration: configuration)
        connect(page)
        let index = pages.firstIndex(of: browser) ?? pages.count - 1
        pages.insert(page, at: index + 1)
        browser = page
        tab = .browser
        return page
    }

    /// 사용자가 직접 연 새 탭. 시작 페이지가 있으면 연다.
    func newUserPage() {
        let page = newPage()
        if let home = Preferences.homepage { page.load(home) }
    }

    /// 이미 열린 주소면 그 탭으로 가고, 아니면 빈 탭이나 새 탭에서 연다.
    func browse(_ url: URL) {
        tab = .browser
        if let page = pages.first(where: { $0.hasPage && $0.url == url }) {
            browser = page
            page.reload()
        } else { (browser.hasPage ? newPage() : browser).load(url) }
    }

    func closePage(_ page: BrowserModel) {
        guard let index = pages.firstIndex(of: page) else { return }
        page.unload()
        pages.remove(at: index)
        if pages.isEmpty {
            let blank = BrowserModel(folder: folder)
            connect(blank)
            pages = [blank]
        }
        if browser === page { browser = pages[min(index, pages.count - 1)] }
    }

    /// 로그인 계정이 바뀌면 다음 요청 때 에이전트를 새로 시작해 이어 간다.
    func reconnect(_ kind: AgentKind) {
        if needsAccount == Account(kind) { needsAccount = nil }
        guard !(isRunning && record.agent == kind) else { return }
        backends.removeValue(forKey: kind)?.stop()
    }

    // MARK: 링크

    /// 대화의 링크를 오른쪽 패널에서 연다. 웹 주소와 HTML은 브라우저, 나머지 파일은 뷰어.
    func open(_ url: URL) {
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            browse(url)
            return
        }
        if let scheme = url.scheme, scheme != "file", scheme != "agentdesk-file" { return }
        var raw = url.absoluteString
        for prefix in ["agentdesk-file:", "file://"] where raw.hasPrefix(prefix) { raw.removeFirst(prefix.count) }
        openPath(raw.removingPercentEncoding ?? raw)
    }

    func openPath(_ reference: String) {
        let target = Self.resolve(reference, in: folder)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            NSSound.beep()
            return
        }
        if target.line == nil, ["html", "htm"].contains((target.path as NSString).pathExtension.lowercased()) {
            browse(URL(fileURLWithPath: target.path))
        } else {
            openFile = target
            tab = .files
        }
    }

    nonisolated static func resolve(_ reference: String, in folder: URL) -> OpenFile {
        var path = reference, line: Int?
        if let m = reference.firstMatch(of: /(?::(\d+)(?:[-:]\d+)?|#L(\d+)(?:-L?\d+)?)$/) {
            line = Int(m.1 ?? m.2 ?? "")
            path = String(reference[..<m.range.lowerBound])
        }
        return OpenFile(path: normalize(path, in: folder), line: line)
    }

    nonisolated static func normalize(_ input: String, in folder: URL) -> String {
        var path = (input as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = folder.path + "/" + path }
        // standardizedFileURL은 /private를 떼어내 프로젝트 폴더 경로와 어긋나므로 직접 정리한다.
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var sessions: [Session] = []
    @Published var selection: UUID?
    @Published var asksWorktree = false
    @Published var showsClone = false
    private let storage: URL

    init() {
        let root = ProcessInfo.processInfo.environment["AGENTDESK_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AgentDesk")
        storage = root
        try? FileManager.default.createDirectory(at: sessionsFolder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: sessionsFolder, includingPropertiesForKeys: nil)) ?? []
        sessions = files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(SessionRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map(makeSession)
        selection = openSessions.first?.id
        if openSessions.isEmpty { newChat() }
        selected?.refreshChanges()
        Accounts.shared.onChange = { [weak self] account in
            if let kind = account.agent { self?.sessions.forEach { $0.reconnect(kind) } }
        }
    }

    private var sessionsFolder: URL { storage.appendingPathComponent("sessions") }
    private func file(_ id: UUID) -> URL { sessionsFolder.appendingPathComponent("\(id.uuidString).json") }

    var openSessions: [Session] { sessions.filter { $0.record.closedAt == nil } }
    var closedSessions: [Session] {
        sessions.filter { $0.record.closedAt != nil }.sorted { $0.record.closedAt! > $1.record.closedAt! }
    }
    var selected: Session? { sessions.first { $0.id == selection } ?? openSessions.first }

    /// 사용 중인 세션을 목록 순서대로 옮겨 다닌다. 끝에서는 반대쪽으로 이어진다.
    func moveSelection(_ step: Int) {
        let open = openSessions
        guard !open.isEmpty else { return }
        guard let index = open.firstIndex(where: { $0.id == selected?.id }) else { selection = open[step > 0 ? 0 : open.count - 1].id; return }
        selection = open[(index + step + open.count) % open.count].id
    }
    func selectSession(at index: Int) {
        if openSessions.indices.contains(index) { selection = openSessions[index].id }
    }

    var recentFolders: [String] {
        var seen = Set<String>()
        return sessions.map(\.record.folder).filter { seen.insert($0).inserted }
    }

    private func makeSession(_ record: SessionRecord) -> Session {
        let session = Session(record: record, storage: storage) { [weak self] in self?.save(record.id) }
        session.onNewChat = { [weak self] in self?.newChat() }
        session.onNotify = { [weak self] title, body in
            // 지금 보고 있는 세션이면 알리지 않는다.
            guard let self, NSApp?.isActive != true || self.selected?.id != record.id else { return }
            Notifier.shared.post(title, body: body, session: record.id)
        }
        return session
    }

    /// 고를 것 없이 바로 시작한다. 에이전트는 설정의 기본값(처음에는 Claude Code).
    func newChat() {
        open(folder: Preferences.startFolder ?? selected?.folder ?? recentFolders.first.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser)
    }

    func open(folder: URL) {
        let current = selected
        if let empty = openSessions.first(where: { $0.record.items.isEmpty && $0.record.folder == folder.path }) {
            selection = empty.id
        } else {
            let agent = Preferences.agent
            let session = makeSession(SessionRecord(agent: agent, folder: folder.path, model: Preferences.model(agent), mode: Preferences.mode(agent)))
            sessions.insert(session, at: 0)
            selection = session.id
            save(session.id)
        }
        // 아무 요청도 하지 않고 떠난 세션은 남기지 않는다.
        if let current, current.id != selection, current.isBlank { purge([current]) }
    }

    private var worktreeBase: URL {
        ProcessInfo.processInfo.environment["AGENTDESK_HOME"] != nil ? storage.appendingPathComponent("worktrees")
            : Preferences.worktreeFolder ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agentdesk/worktrees")
    }

    /// 같은 저장소의 다른 브랜치를 별도 폴더에 꺼내 새 세션을 연다.
    func newWorktree(from session: Session, branch: String) async throws {
        let result = try await Git(folder: session.folder).addWorktree(branch: branch.trimmingCharacters(in: .whitespaces), under: worktreeBase)
        open(folder: result.folder)
        guard let created = selected, created.record.folder == result.folder.path else { return }
        created.record.worktree = result.worktree
        created.record.title = result.worktree.branch
        save(created.id)
    }

    /// worktree 폴더를 지우고, 그 폴더를 쓰던 세션은 원래 폴더로 돌려보낸다.
    func removeWorktree(_ worktree: Worktree) async throws {
        let using = sessions.filter { $0.record.folder == worktree.path || $0.record.folder.hasPrefix(worktree.path + "/") }
        guard !using.contains(where: { $0.isRunning || $0.terminal?.isBusy == true || !$0.editor.buffers.isEmpty }) else {
            throw Git.Failure(message: "이 worktree에서 작업 중이거나 저장하지 않은 파일이 있습니다. 먼저 끝내 주세요.")
        }
        try await Git.removeWorktree(worktree)
        for session in using { session.move(to: URL(fileURLWithPath: worktree.repository)) }
        for session in sessions where session.record.worktree == worktree {
            session.record.worktree = nil
            save(session.id)
        }
    }

    func chooseFolder(prompt: String = "열기", message: String = "에이전트가 이 폴더의 파일과 설정(훅 포함)을 읽고 실행할 수 있으니 신뢰하는 폴더만 여세요.") -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// 목록에서 치우기만 하고 기록은 남긴다. 언제든 다시 열 수 있다.
    func close(_ session: Session) {
        if session.isBlank { purge([session]); return }
        session.stop()
        session.editor.buffers = [:]
        for page in session.pages { session.closePage(page) }
        session.record.closedAt = Date()
        save(session.id)
        selectOpenSession(insteadOf: [session.id], folder: session.folder)
    }

    func reopen(_ session: Session) {
        session.record.closedAt = nil
        session.record.updatedAt = Date()
        save(session.id)
        selection = session.id
    }

    /// 되돌릴 수 없다. 앱의 기록과 스냅샷, 에이전트가 저장한 세션 원본을 지운다. 프로젝트 파일은 건드리지 않는다.
    @discardableResult
    func purge(_ targets: [Session]) -> Task<Void, Never> {
        let ids = Set(targets.map(\.id))
        targets.forEach { $0.stop() }
        sessions.removeAll { ids.contains($0.id) }
        for target in targets {
            try? FileManager.default.removeItem(at: file(target.id))
            try? FileManager.default.removeItem(at: target.attachmentFolder)
        }

        let agentSessions = targets.flatMap(\.record.agentSessions)
        AgentRecords.delete(agentSessions)
        var cleanups: [(tracker: ChangeTracker, keep: [String]?)] = []
        for folder in Set(targets.flatMap { $0.record.snapshots.keys }) {
            let sharing = sessions.filter { other in
                other.record.snapshots[folder].map { other.isRunning || !$0.isEmpty } ?? false
            }
            // 작업 중인 세션이 막 만든 스냅샷을 지우지 않도록, 그때는 정리를 다음 삭제로 미룬다.
            if sharing.contains(where: \.isRunning) { continue }
            cleanups.append((ChangeTracker(project: URL(fileURLWithPath: folder), sessionID: UUID(), storage: storage),
                             sharing.isEmpty ? nil : sharing.flatMap { $0.record.snapshots[folder] ?? [] }))
        }
        if let first = targets.first { selectOpenSession(insteadOf: ids, folder: first.folder) }
        return Task {
            for item in cleanups {
                if let keep = item.keep { await item.tracker.prune(keeping: keep) } else { await item.tracker.removeAll() }
            }
            // 방금 멈춘 에이전트가 종료하면서 기록을 다시 쓸 수 있어 한 번 더 확인한다.
            guard !agentSessions.isEmpty else { return }
            try? await Task.sleep(for: .seconds(2))
            AgentRecords.delete(agentSessions)
        }
    }

    private func selectOpenSession(insteadOf ids: Set<UUID>, folder: URL) {
        if let selection, !ids.contains(selection) { return }
        if let next = openSessions.first { selection = next.id } else { open(folder: folder) }
    }

    func save(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        // 목록은 항상 최근에 쓴 순서. 폴더만 옮긴 것은 순서에 영향을 주지 않는다.
        sessions.sort { $0.record.updatedAt > $1.record.updatedAt }
        // 대화에는 민감한 내용이 있을 수 있어 본인만 읽을 수 있게 저장한다.
        if let data = try? JSONEncoder().encode(session.record) {
            try? data.write(to: file(id), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(id).path)
        }
    }

    func shutdown() {
        for session in sessions { session.stop(); save(session.id) }
    }
}
