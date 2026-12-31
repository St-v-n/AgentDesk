import SwiftUI

/// 커밋 → 푸시 → PR. 버튼을 누른 단계까지만 실행한다.
struct GitSheet: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var state: Git.State?
    @State private var selected: Set<String> = []
    @State private var message = ""
    @State private var newBranch = ""
    @State private var prTitle = ""
    @State private var prBody = ""
    @State private var draft = false
    @State private var working: String?
    @State private var error: String?
    @State private var done: String?
    @ObservedObject private var accounts = Accounts.shared

    private var git: Git { Git(folder: session.folder) }
    private var branchName: String { newBranch.trimmingCharacters(in: .whitespaces) }
    private var canCommit: Bool {
        !selected.isEmpty && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && working == nil && !session.isRunning
            && (state?.branch != nil || !branchName.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("커밋과 PR").font(.headline)
                if let state { Label(state.branch ?? "브랜치 없음", systemImage: "arrow.triangle.branch").foregroundStyle(.secondary) }
                Spacer()
                if let working { ProgressView().controlSize(.small); Text(working).foregroundStyle(.secondary) }
            }
            if let state { content(state) } else if error == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
            if let error {
                ScrollView { Text(error).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 110)
            }
            if let done { Label(done, systemImage: "checkmark.circle.fill").foregroundStyle(.green).textSelection(.enabled) }
            HStack { Spacer(); Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working != nil) }
        }
        .padding(18).frame(width: 600)
        .task { accounts.refresh([.github]); await reload(first: true) }
        .interactiveDismissDisabled(working != nil)
    }

    @ViewBuilder private func content(_ state: Git.State) -> some View {
        if state.files.isEmpty {
            Text("커밋할 변경이 없습니다.").foregroundStyle(.secondary)
        } else {
            HStack {
                Text("커밋할 파일 \(selected.count)/\(state.files.count)").foregroundStyle(.secondary)
                Spacer()
                Button(selected.count == state.files.count ? "모두 해제" : "모두 선택") {
                    selected = selected.count == state.files.count ? [] : Set(state.files.map(\.path))
                }.buttonStyle(.link)
            }
            List(state.files) { file in
                Toggle(isOn: Binding(get: { selected.contains(file.path) }, set: { if $0 { selected.insert(file.path) } else { selected.remove(file.path) } })) {
                    HStack {
                        Text(file.status).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(statusColor(file.status))
                        Text(file.path).lineLimit(1).truncationMode(.middle)
                    }
                }
            }.frame(height: min(CGFloat(state.files.count) * 29 + 20, 190)).border(.quaternary)
            TextField("커밋 메시지", text: $message, axis: .vertical).lineLimit(2...6).textFieldStyle(.roundedBorder)
            HStack {
                TextField("새 브랜치에 커밋 (비우면 \(state.branch ?? "브랜치 이름 필요"))", text: $newBranch).textFieldStyle(.roundedBorder)
                Button("커밋") { commit(state) }.buttonStyle(.borderedProminent).disabled(!canCommit)
            }
            if session.isRunning { Text("에이전트가 작업 중이라 끝난 뒤에 커밋할 수 있습니다.").font(.caption).foregroundStyle(.secondary) }
        }
        if let remote = state.remote, let branch = state.branch {
            Divider()
            HStack {
                Text(state.unpushed == 0 ? "\(remote)에 올릴 커밋이 없습니다" : "\(remote)에 없는 커밋 \(state.unpushed)개").foregroundStyle(.secondary)
                Spacer()
                Button("\(remote)/\(branch)로 푸시") { push(remote, branch) }.disabled(working != nil || state.unpushed == 0)
            }
            if branch == state.defaultBranch || state.defaultBranch == nil && ["main", "master"].contains(branch) {
                Text("PR을 만들려면 위에서 새 브랜치에 커밋하세요. 지금은 기본 브랜치(\(branch))입니다.").font(.caption).foregroundStyle(.secondary)
            } else {
                TextField("PR 제목", text: $prTitle).textFieldStyle(.roundedBorder)
                TextField("PR 설명", text: $prBody, axis: .vertical).lineLimit(2...6).textFieldStyle(.roundedBorder)
                if let status = accounts.status[.github], !status.isLoggedIn {
                    HStack { Text("PR을 만들려면 GitHub 로그인이 필요합니다.").foregroundStyle(.secondary); AccountSettingsLink(label: "설정에서 로그인") }
                }
                HStack {
                    Toggle("초안으로", isOn: $draft)
                    Spacer()
                    Button("푸시하고 PR 만들기") { pullRequest(remote, branch) }
                        .disabled(working != nil || prTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func reload(first: Bool = false) async {
        do {
            let next = try await git.state()
            state = next
            let paths = Set(next.files.map(\.path))
            // 처음에는 이 세션에서 바뀐 파일만 골라 둔다. 원래 있던 다른 작업이 섞이지 않게 한다.
            selected = first ? paths.intersection(session.changes.map { next.prefix + $0.path }) : selected.intersection(paths)
            if prTitle.isEmpty { prTitle = next.lastSubject }
        } catch { self.error = error.localizedDescription }
    }

    private func perform(_ label: String, _ work: @escaping () async throws -> String) {
        working = label
        error = nil
        done = nil
        Task {
            do { done = try await work() } catch { self.error = error.localizedDescription }
            await reload()
            working = nil
        }
    }
    private func commit(_ state: Git.State) {
        perform("커밋하는 중…") {
            let summary = try await git.commit(selected.sorted(), message: message, newBranch: branchName.isEmpty ? nil : branchName, root: state.root)
            session.recordGit("커밋: \(summary)")
            prTitle = String(message.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")[0])
            message = ""
            newBranch = ""
            return "커밋했습니다 · \(summary)"
        }
    }
    private func push(_ remote: String, _ branch: String) {
        perform("푸시하는 중…") {
            try await git.push(remote: remote, branch: branch)
            session.recordGit("푸시: \(remote)/\(branch)")
            return "\(remote)/\(branch)로 푸시했습니다"
        }
    }
    private func pullRequest(_ remote: String, _ branch: String) {
        perform("PR을 만드는 중…") {
            try await git.push(remote: remote, branch: branch)
            let url = try await git.createPullRequest(title: prTitle, body: prBody, branch: branch, draft: draft)
            session.recordGit("PR: \(url.absoluteString)")
            session.open(url)
            return url.absoluteString
        }
    }
}
