import SwiftUI

@main
struct AgentDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = Store()

    var body: some Scene {
        Window("AgentDesk", id: "main") {
            RootView(store: store)
                .frame(minWidth: 980, minHeight: 600)
                .onAppear { delegate.store = store }
        }
        .defaultSize(width: 1440, height: 900)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("새 세션") { store.newChat() }.keyboardShortcut("n")
                Button("새 worktree 세션…") { store.asksWorktree = true }.keyboardShortcut("n", modifiers: [.command, .shift])
                Button("폴더 열기…") { if let url = store.chooseFolder() { store.open(folder: url) } }.keyboardShortcut("o")
                Button("GitHub에서 가져오기…") { store.showsClone = true }
                Divider()
                Button("새 웹 탭") { store.selected?.newUserPage() }.keyboardShortcut("t")
                Divider()
                Button("저장") {
                    if let session = store.selected, let path = session.openFile?.path { session.saveFile(path) }
                }.keyboardShortcut("s")
            }
            TextEditingCommands()
            CommandMenu("세션") {
                Button("다음 세션") { store.moveSelection(1) }.keyboardShortcut(.tab, modifiers: .control)
                Button("이전 세션") { store.moveSelection(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
                Divider()
                ForEach(1..<10, id: \.self) { number in
                    Button("\(number)번째 세션") { store.selectSession(at: number - 1) }
                        .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .control)
                }
            }
            CommandMenu("에이전트") {
                ForEach(Array(AgentKind.allCases.enumerated()), id: \.offset) { index, kind in
                    Button(kind.name) { store.selected?.switchAgent(kind) }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .option])
                }
            }
            CommandMenu("패널") {
                ForEach(Array(InspectorTab.allCases.enumerated()), id: \.offset) { index, tab in
                    Button(tab.rawValue) { store.selected?.tab = tab }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
            }
        }
        Settings { SettingsView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: Store?
    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        // 셸 PATH 조회가 첫 전송을 늦추지 않도록 미리 해 둔다.
        DispatchQueue.global().async { _ = ShellEnvironment.environment }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        Preferences.applyTheme()
        Notifier.shared.onOpen = { [weak self] id in
            if self?.store?.sessions.contains(where: { $0.id == id }) == true { self?.store?.selection = id }
        }
        Notifier.shared.start()
        // 웹 탭을 보는 중의 ⌘W는 창(앱)이 아니라 웹 탭을 닫는다.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
                guard let store = self?.store, event.window?.identifier?.rawValue.hasPrefix("main") == true, event.window?.attachedSheet == nil else { return false }
                // ⇧Tab은 다른 문자로 들어와 메뉴 단축키(⌃⇧Tab)와 맞지 않으므로 여기서 처리한다.
                if flags == [.control, .shift], event.keyCode == 48 { store.moveSelection(-1); return true }
                guard flags == .command, event.keyCode == 13,
                      let session = store.selected, session.tab == .browser, session.browser.hasPage || session.pages.count > 1 else { return false }
                session.closePage(session.browser)
                return true
            }
            return handled ? nil : event
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let busy = (store?.sessions ?? []).filter { $0.isRunning || $0.terminal?.isBusy == true }
            if !busy.isEmpty {
                let alert = NSAlert()
                alert.messageText = "실행 중인 작업이 있습니다. 종료할까요?"
                alert.informativeText = "에이전트 작업과 터미널에서 실행 중인 명령이 중단됩니다: " + busy.map(\.record.title).joined(separator: ", ")
                ["종료", "취소"].forEach { alert.addButton(withTitle: $0) }
                guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            }
            let edited = (store?.sessions ?? []).filter { !$0.editor.buffers.isEmpty }
            guard !edited.isEmpty else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "저장하지 않은 파일이 있습니다"
            alert.informativeText = edited.flatMap { $0.editor.buffers.keys }.map { ($0 as NSString).lastPathComponent }.sorted().joined(separator: ", ")
            ["저장하고 종료", "취소", "저장 안 함"].forEach { alert.addButton(withTitle: $0) }
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                // 하나라도 저장하지 못하면 종료하지 않는다.
                let saved = edited.map { session in session.editor.buffers.keys.map { session.saveFile($0) }.allSatisfy { $0 } }
                if saved.allSatisfy({ $0 }) { return .terminateNow }
                let failure = NSAlert()
                failure.messageText = "저장하지 못한 파일이 있어 종료하지 않았습니다"
                failure.informativeText = "편집하는 동안 디스크의 파일이 바뀌었을 수 있습니다. 코드 탭에서 확인해 주세요."
                failure.runModal()
                return .terminateCancel
            case .alertThirdButtonReturn: return .terminateNow
            default: return .terminateCancel
            }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { store?.shutdown() } }
}

struct RootView: View {
    @ObservedObject var store: Store

    var body: some View {
        NavigationSplitView {
            Sidebar(store: store).navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } detail: {
            if let session = store.selected {
                SessionView(session: session, store: store).id(session.id)
            }
        }
    }
}

struct Sidebar: View {
    @ObservedObject var store: Store
    @State private var closing: Session?
    @State private var purging: [Session] = []
    @AppStorage("showsClosedSessions") private var showsClosed = true
    @State private var query = ""
    @State private var renaming: Session?
    @State private var name = ""
    @State private var branch = ""
    @State private var removing: Worktree?
    @State private var failure: String?

    /// 검색 중이면 맞는 세션과 찾은 부분만, 아니면 전부
    private func filter(_ sessions: [Session]) -> [(session: Session, snippet: String?)] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return sessions.map { ($0, nil) } }
        return sessions.compactMap { session in
            session.match(query).map { (session, $0 == session.record.folder ? nil : $0) }
        }
    }
    @ViewBuilder private func commonActions(_ session: Session) -> some View {
        Button("이름 변경…") { name = session.record.title; renaming = session }
        if let worktree = session.record.worktree {
            Button("worktree 폴더 제거…") { removing = worktree }
        }
    }
    private func attempt(_ work: @escaping () async throws -> Void) {
        Task { do { try await work() } catch { failure = error.localizedDescription } }
    }

    var body: some View {
        List(selection: $store.selection) {
            Section("사용 중인 세션") {
                ForEach(filter(store.openSessions), id: \.session.id) { session, snippet in
                    SidebarRow(session: session, snippet: snippet, actionIcon: "xmark", actionLabel: "세션 닫기") { close(session) }
                        .tag(session.id)
                        .contextMenu { commonActions(session); Divider(); Button("세션 닫기") { close(session) } }
                }
            }
            let closed = store.closedSessions, found = filter(closed)
            if !found.isEmpty {
                Section("닫은 세션 \(found.count)", isExpanded: query.isEmpty ? $showsClosed : .constant(true)) {
                    ForEach(found, id: \.session.id) { session, snippet in
                        SidebarRow(session: session, snippet: snippet, actionIcon: "trash", actionLabel: "완전 삭제…") { purging = [session] }
                            .opacity(0.7).tag(session.id)
                            .contextMenu {
                                Button("다시 열기") { store.reopen(session) }
                                commonActions(session)
                                Divider()
                                Button("완전 삭제…", role: .destructive) { purging = [session] }
                                Button("닫은 세션 모두 완전 삭제…", role: .destructive) { purging = closed }
                            }
                    }
                }
            }
        }
        .safeAreaInset(edge: .top) {
            Button { store.newChat() } label: {
                Label("새 세션", systemImage: "square.and.pencil").frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).padding(.horizontal, 18).padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom) {
            SettingsLink { Label("설정", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 10)
        }
        .sheet(isPresented: $store.showsClone) { CloneSheet(store: store) }
        .searchable(text: $query, placement: .sidebar, prompt: "세션 검색")
        .alert("세션 이름 변경", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { session in
            TextField("이름", text: $name)
            Button("변경") { session.rename(name) }
            Button("취소", role: .cancel) {}
        }
        .alert("새 worktree 세션", isPresented: $store.asksWorktree) {
            TextField("브랜치 이름 (예: feature/login)", text: $branch)
            Button("만들기") {
                let branch = branch
                self.branch = ""
                if let session = store.selected { attempt { try await store.newWorktree(from: session, branch: branch) } }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("‘\(store.selected?.folder.lastPathComponent ?? "")’ 저장소의 브랜치를 별도 폴더에 꺼내 새 세션을 엽니다. 지금 폴더의 파일은 건드리지 않습니다. 커밋하지 않은 변경과 .env처럼 git이 무시하는 파일은 따라오지 않습니다.")
        }
        .confirmationDialog("‘\(removing?.branch ?? "")’ worktree 폴더를 제거할까요?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { worktree in
            Button("제거", role: .destructive) { attempt { try await store.removeWorktree(worktree) } }
        } message: { worktree in
            Text("\(worktree.path)\n브랜치와 커밋은 남고 세션은 원래 폴더로 돌아갑니다. 커밋하지 않은 변경이 있으면 제거되지 않습니다. node_modules처럼 git이 무시하는 파일은 함께 지워집니다.")
        }
        .alert("완료하지 못했습니다", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {} message: { Text(failure ?? "") }
        .onChange(of: store.selection) { store.selected?.refreshChanges() }
        .confirmationDialog(closing?.isRunning == true || closing?.terminal?.isBusy == true ? "작업 중인 세션을 닫을까요?" : "저장하지 않은 파일이 있습니다. 닫을까요?", isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
                            presenting: closing) { session in
            Button(session.isRunning || session.terminal?.isBusy == true ? "중단하고 닫기" : "저장하지 않고 닫기", role: .destructive) { store.close(session) }
        } message: { session in
            Text((session.isRunning ? "진행 중인 작업이 중단됩니다. " : "") + (session.terminal?.isBusy == true ? "터미널에서 실행 중인 명령이 종료됩니다. " : "") + (session.editor.buffers.isEmpty ? "" : "코드 탭에서 수정하고 저장하지 않은 내용은 사라집니다. ") + "대화 기록은 닫은 세션에 남습니다.")
        }
        .purgeConfirmation($purging, store: store)
    }

    private func close(_ session: Session) {
        if session.isRunning || session.terminal?.isBusy == true || !session.editor.buffers.isEmpty { closing = session } else { store.close(session) }
    }
}

extension View {
    func purgeConfirmation(_ targets: Binding<[Session]>, store: Store) -> some View {
        let sessions = targets.wrappedValue
        return confirmationDialog(sessions.count > 1 ? "닫은 세션 \(sessions.count)개를 완전히 삭제할까요?" : "‘\(sessions.first?.record.title ?? "")’ 세션을 완전히 삭제할까요?",
                           isPresented: Binding(get: { !targets.wrappedValue.isEmpty }, set: { if !$0 { targets.wrappedValue = [] } })) {
            Button("완전 삭제", role: .destructive) { store.purge(sessions) }
        } message: {
            Text("대화 내용, 변경 비교용 스냅샷, Claude Code·Codex에 저장된 이 세션의 원본 기록을 지웁니다. 되돌릴 수 없고 터미널에서도 이어서 할 수 없습니다. 프로젝트 파일은 그대로 남습니다." + (sessions.contains { $0.record.worktree != nil } ? " worktree 폴더도 남으니, 필요 없으면 먼저 ‘worktree 폴더 제거’를 하세요." : ""))
        }
    }
}

struct SidebarRow: View {
    @ObservedObject var session: Session
    /// 검색어를 찾은 대화 부분
    let snippet: String?
    let actionIcon: String
    let actionLabel: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: session.record.agent.icon).foregroundStyle(session.record.agent.tint).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.record.title).lineLimit(1)
                Text(snippet ?? (session.record.worktree.map { "⎇ \($0.branch)" }) ?? (session.record.folder as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(snippet == nil ? .head : .tail)
            }
            Spacer(minLength: 0)
            if hovering {
                IconButton(actionIcon, actionLabel, action: action).font(.system(size: 11)).foregroundStyle(.secondary)
            } else if !session.approvals.isEmpty {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange).help("승인을 기다리는 중")
            } else if session.isRunning {
                Spinner()
            }
        }
        .padding(.vertical, 2).contentShape(Rectangle()).onHover { hovering = $0 }.help(session.record.folder)
        .accessibilityAction(named: actionLabel, action)
    }
}

struct SessionView: View {
    @ObservedObject var session: Session
    let store: Store
    @AppStorage(Preferences.Key.chatFont) private var chatFont = Preferences.defaultChatFont
    @AppStorage(Preferences.Key.monospaced) private var monospaced = false
    @AppStorage(Preferences.Key.sendKey) private var sendKey = ""
    var body: some View {
        HSplitView {
            // 글자 크기나 보내기 키를 바꾸면 이미 그린 대화도 다시 그린다.
            ChatView(session: session, store: store).id("\(chatFont) \(sendKey) \(monospaced)").frame(minWidth: 360, idealWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
            Inspector(session: session).frame(minWidth: 420, idealWidth: 700, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(session.record.title)
        .navigationSubtitle("\(session.record.agent.name) · \((session.record.folder as NSString).abbreviatingWithTildeInPath)")
    }
}

struct IconButton: View {
    let icon: String, label: String, action: () -> Void
    init(_ icon: String, _ label: String, action: @escaping () -> Void) { (self.icon, self.label, self.action) = (icon, label, action) }
    var body: some View {
        Button(action: action) { Image(systemName: icon).frame(width: 24, height: 22).contentShape(Rectangle()) }
            .buttonStyle(.borderless).help(label).accessibilityLabel(label)
    }
}

struct EmptyState<Actions: View>: View {
    let icon: String, title: String, message: String
    @ViewBuilder var actions: Actions
    var body: some View {
        ContentUnavailableView { Label(title, systemImage: icon) } description: { Text(message) } actions: { actions }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
