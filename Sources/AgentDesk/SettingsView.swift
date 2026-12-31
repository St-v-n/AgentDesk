import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            AccountsSettings().tabItem { Label("계정", systemImage: "person.crop.circle") }
            GeneralSettings().tabItem { Label("일반", systemImage: "gearshape") }
        }.frame(width: 560, height: 430)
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

private struct GeneralSettings: View {
    @AppStorage("defaultAgent") private var agent = AgentKind.claude.rawValue
    @AppStorage("notifies") private var notifies = true
    var body: some View {
        Form {
            Section("새 세션") {
                Picker("기본 에이전트", selection: $agent) { ForEach(AgentKind.allCases) { Text($0.name).tag($0.rawValue) } }
            }
            ForEach(AgentKind.allCases) { AgentDefaults(agent: $0) }
            Section { Toggle("보고 있지 않은 세션이 끝나거나 승인을 기다리면 알림", isOn: $notifies) }
        }.formStyle(.grouped)
    }
}

private struct AgentDefaults: View {
    let agent: AgentKind
    @AppStorage private var model: String
    @AppStorage private var mode: String
    init(agent: AgentKind) {
        self.agent = agent
        _model = AppStorage(wrappedValue: "", Preferences.modelKey(agent))
        _mode = AppStorage(wrappedValue: agent.modes[0].id, Preferences.modeKey(agent))
    }
    var body: some View {
        Section(agent.name) {
            if agent.models.count > 1 { Picker("기본 모델", selection: $model) { ForEach(agent.models) { Text($0.label).tag($0.id) } } }
            Picker("기본 권한", selection: $mode) { ForEach(agent.modes) { Text("\($0.label) — \($0.hint)").tag($0.id) } }
        }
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
