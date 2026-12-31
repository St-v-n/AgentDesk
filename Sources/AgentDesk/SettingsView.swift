import SwiftUI

struct SettingsView: View {
    enum Tab: String, CaseIterable {
        case accounts = "계정", general = "일반", instructions = "공통 프롬프트", agents = "에이전트", appearance = "화면", tools = "웹·작업 폴더"
        var icon: String {
            switch self {
            case .accounts: "person.crop.circle"
            case .general: "gearshape"
            case .instructions: "text.quote"
            case .agents: "sparkle"
            case .appearance: "textformat.size"
            case .tools: "globe"
            }
        }
    }
    @State var tab = Tab.accounts

    var body: some View {
        HStack(spacing: 0) {
            List(Tab.allCases, id: \.self, selection: Binding(get: { tab }, set: { if let next = $0 { tab = next } })) { Label($0.rawValue, systemImage: $0.icon) }
                .listStyle(.sidebar).frame(width: 170)
            Divider()
            Group {
                switch tab {
                case .accounts: AccountsSettings()
                case .general: GeneralSettings()
                case .instructions: InstructionSettings()
                case .agents: AgentSettings()
                case .appearance: AppearanceSettings()
                case .tools: ToolSettings()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.frame(width: 760, height: 520).navigationTitle("설정")
    }
}

/// 설정 창을 여는 버튼
struct AccountSettingsLink: View {
    let label: String
    var body: some View { SettingsLink { Text(label) } }
}

private struct AccountsSettings: View {
    @ObservedObject private var accounts = Accounts.shared
    @State private var job: AccountJob?
    @State private var leaving: Account?

    var body: some View {
        Form {
            ForEach(Account.allCases) { account in Section { row(account) } }
            Text("로그인은 각 서비스의 공식 도구가 브라우저에서 처리합니다. AgentDesk는 비밀번호나 토큰을 받거나 저장하지 않습니다. 로그인 상태는 이 맥의 터미널과 함께 씁니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .onAppear { accounts.refresh() }
        .sheet(item: $job) { AccountJobSheet(job: $0) }
        .confirmationDialog("\(leaving?.name ?? "")에서 로그아웃할까요?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), presenting: leaving) { account in
            Button("로그아웃", role: .destructive) {
                var user: String?
                if case .loggedIn(let name, _) = accounts.status[account] { user = name }
                job = AccountJob(account: account, title: "\(account.name) 로그아웃", command: account.logoutCommand(user))
            }
        } message: { account in Text("이 맥의 터미널에서 쓰는 \(account.tool)도 함께 로그아웃됩니다.") }
    }

    private func row(_ account: Account) -> some View {
        let status = accounts.status[account]
        return HStack(spacing: 12) {
            Image(systemName: account.icon).font(.title2).foregroundStyle(account.tint).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.name).fontWeight(.semibold)
                detail(account, status)
            }
            Spacer(minLength: 8)
            if accounts.checking.contains(account) { ProgressView().controlSize(.small) }
            switch status {
            case nil: EmptyView()
            case .notInstalled:
                Button("설치…") { job = AccountJob(account: account, title: "\(account.name) 설치", command: account.installCommand) }
            case .loggedIn:
                Button("로그아웃…") { leaving = account }
            case .loggedOut, .unknown:
                login(account)
            }
        }.padding(.vertical, 4)
    }

    @ViewBuilder private func detail(_ account: Account, _ status: Account.Status?) -> some View {
        switch status {
        case nil: Text("확인하는 중…").font(.caption).foregroundStyle(.secondary)
        case .notInstalled: Text("설치되어 있지 않습니다. \(account.purpose)").font(.caption).foregroundStyle(.secondary)
        case .loggedOut: Text("로그인하지 않음. \(account.purpose)").font(.caption).foregroundStyle(.secondary)
        case .loggedIn(let user, let detail):
            Label([user, detail.isEmpty ? nil : detail].compactMap { $0 }.joined(separator: " · "), systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green).textSelection(.enabled)
        case .unknown(let message): Text(message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
        }
    }

    @ViewBuilder private func login(_ account: Account) -> some View {
        let logins = account.logins
        if logins.count == 1 { Button("로그인…") { job = AccountJob(account: account, title: logins[0].label, command: logins[0].command) } } else {
            Menu("로그인…") {
                ForEach(logins, id: \.command) { item in Button(item.label) { job = AccountJob(account: account, title: item.label, command: item.command) } }
            }.fixedSize()
        }
    }
}

struct AccountJob: Identifiable {
    let id = UUID()
    var account: Account
    var title: String
    var command: String
}

/// 공식 CLI를 앱 안의 터미널에서 실행한다. 코드 입력이나 확인 질문에도 바로 답할 수 있다.
private struct AccountJobSheet: View {
    let job: AccountJob
    @Environment(\.dismiss) private var dismiss
    @StateObject private var terminal: TerminalModel

    init(job: AccountJob) {
        self.job = job
        // 로그인 주소는 이미 로그인된 기본 브라우저에서 연다.
        _terminal = StateObject(wrappedValue: TerminalModel(folder: FileManager.default.homeDirectoryForCurrentUser, command: job.command) { NSWorkspace.shared.open($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(job.title).font(.headline)
            Text("$ " + job.command).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            TerminalHost(model: terminal).padding(6).background(Color(nsColor: .textBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                if terminal.exited {
                    Label(terminal.succeeded ? "완료했습니다" : "완료하지 못했습니다. 위 내용을 확인해 주세요.", systemImage: terminal.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(terminal.succeeded ? .green : .orange)
                } else { Text("브라우저가 열리면 거기서 진행하고, 질문이 나오면 위 화면에 입력하세요.").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(terminal.exited ? "닫기" : "취소") { dismiss() }
            }
        }
        .padding(16).frame(width: 640, height: 420)
        .onChange(of: terminal.exited) { if terminal.exited { Accounts.shared.finished(job.account) } }
        .onDisappear { terminal.terminate() }
    }
}

/// 폴더를 고르거나 기본값으로 되돌리는 줄
private struct FolderRow: View {
    let title: String, fallback: String
    @Binding var path: String
    var body: some View {
        LabeledContent(title) {
            HStack {
                Text(path.isEmpty ? fallback : (path as NSString).abbreviatingWithTildeInPath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                if !path.isEmpty { Button("기본값") { path = "" } }
                Button("선택…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { path = url.path }
                }
            }
        }
    }
}

private struct GeneralSettings: View {
    @AppStorage(Preferences.Key.agent) private var agent = AgentKind.claude.rawValue
    @AppStorage(Preferences.Key.folder) private var folder = ""
    @AppStorage(Preferences.Key.scope) private var scope = ChangeScope.session.rawValue
    @AppStorage(Preferences.Key.sendKey) private var sendKey = ""
    @AppStorage(Preferences.Key.notifies) private var notifies = true
    @AppStorage(Preferences.Key.notifiesApproval) private var notifiesApproval = true
    @AppStorage(Preferences.Key.sound) private var sound = true
    @State private var resetting = false
    var body: some View {
        Form {
            Section("새 세션") {
                Picker("기본 에이전트", selection: $agent) { ForEach(AgentKind.allCases) { Text($0.name).tag($0.rawValue) } }
                FolderRow(title: "시작 폴더", fallback: "보고 있던 세션의 폴더", path: $folder)
                Picker("변경 탭 비교 범위", selection: $scope) { ForEach(ChangeScope.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) } }
            }
            Section("입력") {
                Picker("보내기 키", selection: $sendKey) {
                    Text("Return (줄바꿈은 Shift+Return)").tag("")
                    Text("⌘Return (줄바꿈은 Return)").tag("command")
                }
            }
            Section("보고 있지 않은 세션의 알림") {
                Toggle("작업이 끝났을 때", isOn: $notifies)
                Toggle("승인이나 답변이 필요할 때", isOn: $notifiesApproval)
                Toggle("소리", isOn: $sound).disabled(!notifies && !notifiesApproval)
            }
            Section {
                Button("설정 초기화…") { resetting = true }
                    .confirmationDialog("설정을 처음 상태로 되돌릴까요?", isPresented: $resetting) {
                        Button("초기화", role: .destructive) {
                            Preferences.Key.resettable.forEach(Preferences.defaults.removeObject)
                            Preferences.applyTheme()
                        }
                    } message: { Text("공통 프롬프트, 로그인, 대화 기록은 그대로 남습니다.") }
            }
        }.formStyle(.grouped)
    }
}

private struct InstructionSettings: View {
    @AppStorage(Preferences.Key.instructions) private var saved = ""
    @AppStorage(Preferences.Key.usesInstructions) private var enabled = true
    /// 저장하지 않고 다른 탭에 다녀와도 쓰던 글이 남는다.
    @MainActor private static var unsaved: String?
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("모든 세션에 공통 프롬프트 적용", isOn: $enabled)
            TextEditor(text: $text).font(.system(size: 12.5, design: .monospaced)).scrollContentBackground(.hidden).padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty { Text("예: 항상 한국어로 답한다.\n테스트를 실행한 뒤 결과를 알려 준다.").foregroundStyle(.tertiary).padding(12).allowsHitTesting(false) }
                }
                .disabled(!enabled).opacity(enabled ? 1 : 0.5)
            HStack {
                Text(text == saved ? "\(saved.count)자" : "저장하지 않은 변경이 있습니다").foregroundStyle(text == saved ? .secondary : Color.orange)
                Spacer()
                Button("되돌리기") { text = saved }.disabled(text == saved)
                Button("저장") { saved = text }.buttonStyle(.borderedProminent).disabled(text == saved)
            }
            Text("Claude Code와 Codex의 모든 세션에 적용됩니다. 진행 중인 세션에는 저장한 뒤 다음 요청부터 반영됩니다. / 로 시작하는 명령에는 붙지 않습니다. 프로젝트별 지침은 지금처럼 각 폴더의 CLAUDE.md나 AGENTS.md를 쓰면 됩니다.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20).onAppear { text = Self.unsaved ?? saved }.onDisappear { Self.unsaved = text == saved ? nil : text }
    }
}

private struct AgentSettings: View {
    @AppStorage(Preferences.Key.allowed) private var allowed = ""
    @AppStorage(Preferences.Key.denied) private var denied = ""
    var body: some View {
        Form {
            ForEach(AgentKind.allCases) { AgentDefaults(agent: $0) }
            Section("Claude Code 도구 권한") {
                TextField("묻지 않고 허용", text: $allowed, prompt: Text("Bash(git status)\nBash(npm test *)"), axis: .vertical).lineLimit(2...6)
                TextField("항상 금지", text: $denied, prompt: Text("Bash(rm *)"), axis: .vertical).lineLimit(2...6)
                Text("한 줄에 하나씩 적습니다. 허용한 도구는 승인 없이 바로 실행됩니다. ‘Bash’만 적으면 모든 명령을 허용하니 주의하세요.").font(.caption).foregroundStyle(.secondary)
            }
            Text("모델과 권한의 기본값은 새 세션부터, 추론 강도와 도구 권한은 진행 중인 세션에도 다음 요청부터 적용됩니다.").font(.caption).foregroundStyle(.secondary)
        }.formStyle(.grouped)
    }
}

private struct AgentDefaults: View {
    let agent: AgentKind
    @AppStorage private var model: String
    @AppStorage private var mode: String
    @AppStorage private var effort: String
    @AppStorage private var extra: String
    init(agent: AgentKind) {
        self.agent = agent
        _model = AppStorage(wrappedValue: "", Preferences.Key.model(agent))
        _mode = AppStorage(wrappedValue: agent.modes[0].id, Preferences.Key.mode(agent))
        _effort = AppStorage(wrappedValue: "", Preferences.Key.effort(agent))
        _extra = AppStorage(wrappedValue: "", Preferences.Key.models(agent))
    }
    var body: some View {
        Section(agent.name) {
            Picker("기본 모델", selection: $model) {
                ForEach(agent.models) { Text($0.label).tag($0.id) }
                if !agent.models.contains(where: { $0.id == model }) { Text(model).tag(model) }
            }
            Picker("기본 권한", selection: $mode) { ForEach(agent.modes) { Text("\($0.label) — \($0.hint)").tag($0.id) } }
            Picker("추론 강도", selection: $effort) {
                Text("\(agent.name) 설정을 따름").tag("")
                ForEach(agent.efforts, id: \.self) { Text($0).tag($0) }
            }
            TextField("모델 추가", text: $extra, prompt: Text("모델 이름을 한 줄에 하나씩"), axis: .vertical).lineLimit(1...4)
        }
    }
}

private struct AppearanceSettings: View {
    @AppStorage(Preferences.Key.theme) private var theme = ""
    @AppStorage(Preferences.Key.chatFont) private var chatFont = Preferences.defaultChatFont
    @AppStorage(Preferences.Key.codeFont) private var codeFont = Preferences.defaultCodeFont
    @AppStorage(Preferences.Key.wraps) private var wraps = false
    @AppStorage(Preferences.Key.monospaced) private var monospaced = false
    var body: some View {
        Form {
            Picker("테마", selection: $theme) {
                Text("시스템 설정을 따름").tag("")
                Text("밝게").tag("light")
                Text("어둡게").tag("dark")
            }.onChange(of: theme) { Preferences.applyTheme() }
            Picker("대화 글꼴", selection: $monospaced) {
                Text("시스템 글꼴").tag(false)
                Text("고정폭 (터미널처럼)").tag(true)
            }
            Stepper("대화 글자 크기  \(chatFont.formatted())", value: $chatFont, in: 9...24, step: 0.5)
            Stepper("코드·터미널 글자 크기  \(codeFont.formatted())", value: $codeFont, in: 9...24, step: 0.5)
            Toggle("코드 편집기에서 긴 줄 줄바꿈", isOn: $wraps)
        }.formStyle(.grouped)
    }
}

private struct ToolSettings: View {
    @AppStorage(Preferences.Key.homepage) private var homepage = ""
    @AppStorage(Preferences.Key.search) private var search = Preferences.Search.google.rawValue
    @AppStorage(Preferences.Key.worktrees) private var worktrees = ""
    var body: some View {
        Form {
            Section("웹") {
                TextField("새 탭 시작 페이지", text: $homepage, prompt: Text("비워 두면 빈 탭 (예: localhost:3000)"))
                Picker("검색 엔진", selection: $search) { ForEach(Preferences.Search.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) } }
            }
            Section("작업 폴더") {
                FolderRow(title: "worktree를 만들 위치", fallback: "~/.agentdesk/worktrees", path: $worktrees)
            }
        }.formStyle(.grouped)
    }
}

/// GitHub 저장소를 골라 내려받고 새 세션으로 연다.
struct CloneSheet: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var accounts = Accounts.shared
    @State private var repositories: [Git.Repository]?
    @State private var query = ""
    @State private var selected: String?
    @State private var working = false
    @State private var error: String?

    /// 목록에 없는 저장소도 owner/name이나 주소로 받을 수 있다.
    private var target: String? {
        let typed = query.trimmingCharacters(in: .whitespaces)
        return selected ?? (Git.isRepositoryName(typed) ? typed : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("GitHub에서 가져오기").font(.headline)
            if let status = accounts.status[.github], !status.isLoggedIn {
                EmptyState(icon: "person.crop.circle.badge.questionmark", title: "GitHub에 로그인해 주세요", message: "설정의 계정에서 로그인하면 내 저장소가 여기에 나옵니다.") {
                    AccountSettingsLink(label: "설정 열기")
                }
            } else {
                TextField("검색하거나 owner/name 입력", text: $query).textFieldStyle(.roundedBorder).onChange(of: query) { selected = nil }
                if let repositories {
                    let list = repositories.filter { query.isEmpty || $0.nameWithOwner.localizedCaseInsensitiveContains(query) || ($0.description ?? "").localizedCaseInsensitiveContains(query) }
                    List(list, selection: $selected) { repository in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) { Text(repository.nameWithOwner); if repository.isPrivate { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) } }
                            if let text = repository.description, !text.isEmpty { Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }.tag(repository.nameWithOwner)
                    }
                } else if error == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) } else { Spacer() }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).lineLimit(5) }
            HStack {
                if working { ProgressView().controlSize(.small); Text("내려받는 중…").foregroundStyle(.secondary) }
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button("폴더를 골라 가져오기…", action: clone).buttonStyle(.borderedProminent).disabled(target == nil || working)
            }
        }
        .padding(16).frame(width: 540, height: 460)
        .interactiveDismissDisabled(working)
        .onAppear { accounts.refresh([.github]) }
        .task(id: accounts.status[.github]?.isLoggedIn) {
            guard accounts.status[.github]?.isLoggedIn == true, repositories == nil else { return }
            do { repositories = try await Git.repositories(); error = nil } catch { self.error = error.localizedDescription }
        }
    }

    private func clone() {
        guard let target, let parent = store.chooseFolder(prompt: "여기에 저장", message: "저장소를 넣을 상위 폴더를 고르세요. 그 안에 새 폴더가 생깁니다.") else { return }
        working = true
        error = nil
        Task {
            do {
                let folder = try await Git(folder: parent).clone(target)
                store.open(folder: folder)
                dismiss()
            } catch { self.error = error.localizedDescription }
            working = false
        }
    }
}
