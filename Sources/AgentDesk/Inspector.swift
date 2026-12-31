import SwiftUI

struct Inspector: View {
    @ObservedObject var session: Session

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(InspectorTab.allCases, id: \.self, content: tabButton)
                Spacer(minLength: 0)
            }.padding(.horizontal, 8).padding(.vertical, 5)
            Divider()
            switch session.tab {
            case .changes: ChangesPane(session: session)
            case .files: FilesPane(session: session, editor: session.editor).id(session.record.folder)
            case .browser: BrowserPane(session: session, model: session.browser)
            case .terminal: TerminalPane(session: session)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// 글자 폭에 맞춘 탭. 기본 segmented 스타일은 칸을 똑같이 늘려 좌우가 빈다.
    private func tabButton(_ tab: InspectorTab) -> some View {
        let selected = session.tab == tab
        return Button { session.tab = tab } label: {
            HStack(spacing: 5) {
                Text(tab.rawValue).fontWeight(selected ? .semibold : .regular)
                if tab == .changes, !session.changes.isEmpty {
                    Text("\(session.changes.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(selected ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

func statusColor(_ status: String) -> Color {
    switch status {
    case "A": .green
    case "D": .red
    default: .orange
    }
}

/// 되돌릴 대상. 확인 창과 실행에 함께 쓴다.
struct RevertRequest: Identifiable {
    let id = UUID()
    var title: String
    var paths: [String]?
    var tree: String
}

extension View {
    func revertConfirmation(_ request: Binding<RevertRequest?>, session: Session) -> some View {
        confirmationDialog(request.wrappedValue?.title ?? "", isPresented: Binding(get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } }),
                           presenting: request.wrappedValue) { item in
            Button("되돌리기", role: .destructive) { Task { await session.revert(item.paths, to: item.tree) } }
        } message: { _ in
            Text("그 뒤에 직접 고친 내용이나 다른 세션이 고친 내용도 함께 되돌아가고, 새로 생긴 파일은 삭제됩니다. 대화는 그대로 남습니다. 실행 직후 취소할 수 있습니다.")
        }
    }
}

struct ChangesPane: View {
    @ObservedObject var session: Session
    @AppStorage(Preferences.Key.codeFont) private var codeFont = Preferences.defaultCodeFont
    @State private var reverting: RevertRequest?
    @State private var showsGit = false
    @State private var commenting: LineComment?
    @FocusState private var commentFocused: Bool

    private func startComment(_ url: URL, _ patch: (path: String, text: String)) {
        guard session.record.closedAt == nil, let target = CodeHTML.commentTarget(url) else { return }
        let line = CodeHTML.parseDiff(patch.text).first { $0.kind != .hunk && (target.removed ? $0.kind == .removed && $0.old == target.line : $0.new == target.line) }
        commenting = LineComment(path: patch.path, line: target.line, removed: target.removed, code: line?.text ?? "")
        commentFocused = true
    }
    private func finishComment() {
        guard var comment = commenting else { return }
        comment.text = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !comment.text.isEmpty { session.comments.append(comment) }
        commenting = nil
    }
    private var commentBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(commenting?.place ?? "").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            HStack {
                TextField("이 줄에 대해 할 말", text: Binding(get: { commenting?.text ?? "" }, set: { commenting?.text = $0 }))
                    .textFieldStyle(.roundedBorder).focused($commentFocused).onSubmit(finishComment).onExitCommand { commenting = nil }
                Button("취소") { commenting = nil }
                Button("추가", action: finishComment).buttonStyle(.borderedProminent)
            }.controlSize(.small)
        }.padding(10).background(Color(nsColor: .controlBackgroundColor))
    }

    private func askRevert(_ path: String?) {
        guard let tree = session.comparisonTree else { return }
        let since = session.scope == .session ? "이 세션을 시작하기 전" : "마지막 요청 전"
        reverting = RevertRequest(title: path.map { "‘\(($0 as NSString).lastPathComponent)’ 파일을 \(since) 상태로 되돌릴까요?" }
            ?? "바뀐 파일 \(session.changes.count)개를 모두 \(since) 상태로 되돌릴까요?", paths: path.map { [$0] } ?? session.changes.map(\.path), tree: tree)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("범위", selection: $session.scope) {
                    ForEach(ChangeScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().frame(width: 124, alignment: .leading)
                Text("+\(session.changes.reduce(0) { $0 + $1.added })").foregroundStyle(.green)
                Text("−\(session.changes.reduce(0) { $0 + $1.deleted })").foregroundStyle(.red)
                Spacer()
                if session.record.undo != nil {
                    Button("되돌리기 취소") { Task { await session.undoRevert() } }.disabled(!session.canRevert)
                }
                if !session.changes.isEmpty {
                    Button("모두 되돌리기…") { askRevert(nil) }.disabled(!session.canRevert)
                }
                Button("커밋…") { showsGit = true }.disabled(session.record.closedAt != nil)
                IconButton("arrow.clockwise", "다시 확인") { session.refreshChanges() }
            }.controlSize(.small).monospacedDigit().padding(.horizontal, 8).padding(.vertical, 6)
            .revertConfirmation($reverting, session: session)
            .sheet(isPresented: $showsGit) { GitSheet(session: session) }
            .onChange(of: session.selectedChange) { commenting = nil }
            Divider()
            if session.trackingFailed {
                EmptyState(icon: "exclamationmark.triangle", title: "변경 사항을 추적할 수 없습니다",
                           message: "홈처럼 넓은 폴더에서는 추적하지 않습니다. 입력창에 cd 경로를 입력해 프로젝트 폴더로 이동해 주세요.") {}
            } else if session.changes.isEmpty {
                EmptyState(icon: "checkmark.circle", title: "변경된 파일이 없습니다",
                           message: "대화를 시작한 뒤 바뀐 파일이 여기에 표시됩니다.") {}
            } else {
                HSplitView {
                    List(session.changes, selection: $session.selectedChange) { change in
                        row(change).tag(change.path).contextMenu {
                            Button("이 파일 되돌리기…") { askRevert(change.path) }.disabled(!session.canRevert)
                        }
                    }
                        .frame(minWidth: 150, idealWidth: 210, maxWidth: 230)
                    VStack(spacing: 0) {
                        if let patch = session.patch {
                            PathBar(session: session, path: patch.path) {
                                IconButton("arrow.uturn.backward", "이 파일 되돌리기…") { askRevert(patch.path) }.disabled(!session.canRevert)
                                IconButton("square.and.pencil", "파일 열어서 편집") {
                                    session.openFile = Session.resolve(patch.path, in: session.folder)
                                    session.tab = .files
                                }
                            }
                            CodeWebView(key: patch.path + " \(codeFont)", html: CodeHTML.diff(patch.text, path: patch.path, comments: session.comments)) { startComment($0, patch) }
                            if commenting != nil { Divider(); commentBar }
                        } else { Color.clear }
                    }.frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func row(_ change: FileChange) -> some View {
        let path = change.path as NSString
        return HStack(spacing: 7) {
            Text(change.status).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(statusColor(change.status))
            VStack(alignment: .leading, spacing: 0) {
                Text(path.lastPathComponent).lineLimit(1).strikethrough(change.status == "D")
                if !path.deletingLastPathComponent.isEmpty {
                    Text(path.deletingLastPathComponent).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 2)
            Text(change.isBinary ? "bin" : "+\(change.added) −\(change.deleted)").font(.caption2).foregroundStyle(.secondary).monospacedDigit().fixedSize()
        }.help(change.path)
    }
}

struct PathBar<Actions: View>: View {
    let session: Session
    let path: String
    @ViewBuilder var actions: Actions
    var body: some View {
        HStack {
            Text(path).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Spacer(minLength: 4)
            actions
            OpenWithMenu(path: Session.resolve(path, in: session.folder).path)
            IconButton("folder", "Finder에서 보기") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Session.resolve(path, in: session.folder).path)])
            }
        }.padding(.horizontal, 10).padding(.vertical, 3)
        Divider()
    }
}

/// 이 파일을 열 수 있는 다른 앱. 누르면 기본 앱으로 연다.
struct OpenWithMenu: View {
    let path: String
    var body: some View {
        let url = URL(fileURLWithPath: path)
        Menu {
            ForEach(NSWorkspace.shared.urlsForApplications(toOpen: url).prefix(15), id: \.self) { app in
                Button(FileManager.default.displayName(atPath: app.path)) { NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) }
            }
        } label: { Image(systemName: "arrow.up.forward.app") } primaryAction: { if !NSWorkspace.shared.open(url) { NSSound.beep() } }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("다른 앱에서 열기 (길게 누르면 앱 선택)").accessibilityLabel("다른 앱에서 열기")
    }
}

struct TreeEntry: Identifiable, Equatable {
    var path: String
    var depth: Int
    var isDirectory: Bool
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }

    /// 펼친 폴더만 읽어 화면에 보일 줄을 만든다.
    static func visible(root: String, expanded: Set<String>, depth: Int = 0) -> [TreeEntry] {
        let manager = FileManager.default
        let names = ((try? manager.contentsOfDirectory(atPath: root)) ?? []).filter { $0 != ".git" && $0 != ".DS_Store" }
        let entries = names.map { name -> TreeEntry in
            var isDirectory: ObjCBool = false
            let path = root + "/" + name
            manager.fileExists(atPath: path, isDirectory: &isDirectory)
            return TreeEntry(path: path, depth: depth, isDirectory: isDirectory.boolValue)
        }.sorted { $0.isDirectory != $1.isDirectory ? $0.isDirectory : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return entries.flatMap { entry in
            entry.isDirectory && expanded.contains(entry.path)
                ? [entry] + visible(root: entry.path, expanded: expanded, depth: depth + 1) : [entry]
        }
    }
}

struct FilesPane: View {
    @ObservedObject var session: Session
    @ObservedObject var editor: EditorStore
    @State private var expanded: Set<String> = []
    @State private var entries: [TreeEntry] = []

    var body: some View {
        HSplitView {
            List(selection: Binding(get: { session.openFile?.path }, set: { path in
                guard let path, let entry = entries.first(where: { $0.path == path }) else { return }
                if entry.isDirectory { toggle(path) } else { session.openFile = OpenFile(path: path) }
            })) {
                ForEach(entries) { row($0).tag($0.path) }
            }
            .frame(minWidth: 150, idealWidth: 210, maxWidth: 230)
            Group {
                if let file = session.openFile {
                    FileViewer(session: session, editor: editor, file: file, version: session.diskVersion)
                } else {
                    EmptyState(icon: "doc.text", title: "파일을 선택하세요", message: "왼쪽 트리나 대화의 파일 이름을 누르면 열립니다.") {}
                }
            }.frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { reveal(); reload() }
        .onChange(of: session.openFile) { reveal(); reload() }
        .onChange(of: session.diskVersion) { reload() }
    }

    private func toggle(_ path: String) { expanded.formSymmetricDifference([path]); reload() }
    private func reload() { entries = TreeEntry.visible(root: session.folder.path, expanded: expanded) }
    private func reveal() {
        guard var path = session.openFile?.path, path.hasPrefix(session.folder.path + "/") else { return }
        while true {
            path = (path as NSString).deletingLastPathComponent
            if path.count <= session.folder.path.count { break }
            expanded.insert(path)
        }
    }

    private func row(_ entry: TreeEntry) -> some View {
        let relative = String(entry.path.dropFirst(session.folder.path.count + 1))
        let status = session.changes.first { entry.isDirectory ? $0.path.hasPrefix(relative + "/") : $0.path == relative }?.status
        return HStack(spacing: 5) {
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                .rotationEffect(.degrees(expanded.contains(entry.path) ? 90 : 0)).opacity(entry.isDirectory ? 1 : 0).frame(width: 10)
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc").foregroundStyle(entry.isDirectory ? Color.accentColor.opacity(0.8) : .secondary).frame(width: 16)
            Text(entry.name).lineLimit(1).foregroundStyle(status.map(statusColor) ?? .primary)
            Spacer(minLength: 0)
            if editor.buffers[entry.path] != nil { Circle().fill(Color.accentColor).frame(width: 6, height: 6).help("저장하지 않음") }
            if let status {
                if entry.isDirectory { Circle().fill(.orange).frame(width: 5, height: 5) } else {
                    Text(status).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(statusColor(status))
                }
            }
        }
        .padding(.leading, CGFloat(entry.depth) * 13).contentShape(Rectangle())
    }
}

struct FileViewer: View {
    @ObservedObject var session: Session
    @ObservedObject var editor: EditorStore
    let file: OpenFile
    let version: Int
    @AppStorage(Preferences.Key.codeFont) private var codeFont = Preferences.defaultCodeFont
    @AppStorage(Preferences.Key.wraps) private var wraps = false
    @State private var loaded: (path: String, content: Content)?

    private enum Content { case text(String), image(NSImage), message(String) }

    private static func load(_ path: String) -> Content {
        let attributes = try? FileManager.default.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath)
        guard let size = attributes?[.size] as? Int else { return .message("파일이 삭제되었거나 읽을 수 없습니다.") }
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "ico", "icns"].contains((path as NSString).pathExtension.lowercased()),
           let image = NSImage(contentsOfFile: path) { return .image(image) }
        guard size < 2_000_000 else { return .message("2MB가 넘는 파일은 열 수 없습니다.") }
        guard let data = FileManager.default.contents(atPath: path) else { return .message("파일을 읽을 수 없습니다.") }
        guard !data.prefix(8000).contains(0), let text = String(data: data, encoding: .utf8) else { return .message("텍스트 파일이 아닙니다.") }
        return .text(text)
    }
    private func reload() { loaded = (file.path, Self.load(file.path)) }
    private func save(overwrite: Bool = false) { session.saveFile(file.path, overwrite: overwrite); reload() }

    var body: some View {
        VStack(spacing: 0) {
            PathBar(session: session, path: file.path.replacingOccurrences(of: session.folder.path + "/", with: "")) {
                if editor.buffers[file.path] != nil {
                    Button("저장") { save() }.controlSize(.small).help("저장 (⌘S)")
                }
                if ["html", "htm", "svg", "pdf"].contains((file.path as NSString).pathExtension.lowercased()) {
                    IconButton("globe", "웹 탭에서 보기") {
                        session.browse(URL(fileURLWithPath: file.path))
                    }
                }
            }
            if let loaded, loaded.path == file.path { content(loaded.content) } else { Color.clear }
        }
        .onAppear(perform: reload)
        .onChange(of: file.path) { reload() }
        .onChange(of: version) { reload() }
    }

    @ViewBuilder private func content(_ content: Content) -> some View {
        let buffer = editor.buffers[file.path]
        switch content {
        case .text(let disk):
            if let buffer, buffer.original != disk { conflictBar(deleted: false) }
            if let error = editor.error { warning(error) { Button("닫기") { editor.error = nil } } }
            CodeEditor(path: file.path, text: buffer?.text ?? disk, line: file.line, isEditable: session.record.closedAt == nil, fontSize: codeFont, wraps: wraps) {
                editor.edit(file.path, text: $0, disk: disk)
            }
        case .image(let image):
            Image(nsImage: image).resizable().scaledToFit().padding(20)
                .frame(maxWidth: max(image.size.width, 64) + 40, maxHeight: max(image.size.height, 64) + 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .message(let message):
            if buffer != nil { conflictBar(deleted: true) }
            EmptyState(icon: "doc", title: "열 수 없습니다", message: message) {}
        }
    }

    private func conflictBar(deleted: Bool) -> some View {
        warning(deleted ? "편집하는 동안 파일이 삭제되었습니다." : "편집하는 동안 파일이 디스크에서 바뀌었습니다.") {
            Button(deleted ? "내 편집 버리기" : "바뀐 내용 불러오기") { editor.buffers[file.path] = nil }
            Button("내 편집으로 저장") { save(overwrite: true) }
        }
    }

    private func warning<Actions: View>(_ text: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).lineLimit(2)
            Spacer(minLength: 4)
            actions()
        }.font(.callout).controlSize(.small).padding(.horizontal, 10).padding(.vertical, 6).background(Color.orange.opacity(0.12))
    }
}
