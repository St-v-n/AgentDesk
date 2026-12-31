import SwiftUI

struct ChatView: View {
    @ObservedObject var session: Session
    let store: Store
    @State private var atBottom = true
    @State private var purging: [Session] = []
    @State private var reverting: RevertRequest?

    var body: some View {
        VStack(spacing: 0) {
            if session.record.items.isEmpty {
                banner
            } else {
                transcript
            }
            VStack(spacing: 8) {
                ForEach(session.approvals) { request in
                    ApprovalCard(request: request, folder: session.folder.path) { session.respond(request, $0) }.id(request.id)
                }
                if let account = session.needsAccount, session.record.closedAt == nil {
                    HStack {
                        Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
                        Text(account.agent?.isInstalled == false ? "\(account.name)를 설치하고 로그인해 주세요" : "\(account.name) 로그인이 필요합니다")
                        Spacer()
                        AccountSettingsLink(label: "설정에서 연동")
                    }.padding(10).background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                }
                if session.record.closedAt == nil { Composer(session: session, store: store) } else { closedBar }
            }.padding(.horizontal, 16).padding(.bottom, 14).padding(.top, 6)
        }
        .font(.chat(12.5))
        .background(Color(nsColor: .textBackgroundColor))
        .environment(\.openURL, OpenURLAction { session.open($0); return .handled })
        .revertConfirmation($reverting, session: session)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard session.record.closedAt == nil, !files.isEmpty else { return false }
            session.attach(files: files)
            return true
        }
    }

    private var closedBar: some View {
        HStack(spacing: 10) {
            Text("닫은 세션입니다").foregroundStyle(.secondary)
            Spacer()
            Button("완전 삭제…", role: .destructive) { purging = [session] }
            Button("다시 열기") { store.reopen(session) }.buttonStyle(.borderedProminent)
        }
        .padding(11).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .purgeConfirmation($purging, store: store)
    }

    private var banner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: session.record.agent.icon).foregroundStyle(session.record.agent.tint)
                Text(session.record.agent.name).fontWeight(.bold)
            }
            Text((session.record.folder as NSString).abbreviatingWithTildeInPath).foregroundStyle(.secondary).textSelection(.enabled)
            Text(Command.helpText).foregroundStyle(.secondary).lineSpacing(4).padding(.top, 12)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    let items = session.record.items
                    ForEach(TranscriptRow.rows(items)) { row in
                        let index = row.range.lowerBound, item = items[index]
                        // 답변이 시작되거나 에이전트가 바뀌는 곳에만 이름을 붙인다.
                        if let agent = item.agent, index == 0 || items[index - 1].agent != agent {
                            HStack(spacing: 6) {
                                Image(systemName: agent.icon).foregroundStyle(agent.tint)
                                Text(agent.name).fontWeight(.semibold).foregroundStyle(.secondary)
                            }.font(.prose(12)).padding(.top, 6)
                        }
                        if row.range.count > 1 {
                            ToolGroup(tools: items[row.range].compactMap(\.tool), live: session.isRunning && row.range.upperBound == items.count, session: session)
                                .frame(maxWidth: 780, alignment: .leading)
                        } else {
                            ItemView(item: item, session: session, canRevert: session.canRevert) { tree in
                                reverting = RevertRequest(title: "이 요청을 보내기 전 상태로 파일을 되돌릴까요?", paths: nil, tree: tree)
                            }
                            if TranscriptRow.endsAnswer(items, index, running: session.isRunning) { CopyButton(text: item.text, label: "답변 복사").padding(.top, -4) }
                        }
                    }
                    if session.isRunning || session.isReverting, session.approvals.isEmpty {
                        HStack(spacing: 8) { Spinner(); Text(session.isReverting ? "되돌리는 중…" : "작업 중…").foregroundStyle(.secondary) }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 16)
            }
            // defaultScrollAnchor(.bottom)는 LazyVStack·scrollTo와 함께 쓰면 레이아웃이 무한 반복해 앱이 죽는다.
            // 세션을 열면 마지막 대화를 보여 준다. 처음에는 줄 높이가 어림값이라 한 번으로는 끝에 닿지 않으므로
            // 자리 잡을 때까지 되풀이하고, 그 사이 사용자가 위로 올리면 멈춘다.
            .task {
                for delay in [0, 30, 50, 80, 120, 200, 300] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled, atBottom else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 60
            } action: { old, new in
                // 내용이 늘어난 것이 아니라 사용자가 위로 올렸을 때만 따라가기를 멈춘다.
                if new { atBottom = true } else if old, NSApp.currentEvent?.type == .scrollWheel { atBottom = false }
            }
            .onChange(of: session.record.items) { old, new in
                if new.last?.kind == .user, new.count > old.count { atBottom = true }
                if atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
}

/// 대화에 그릴 한 줄. 이어진 도구 실행은 하나로 묶는다.
struct TranscriptRow: Identifiable, Equatable {
    let id: UUID
    var range: Range<Int>

    static func rows(_ items: [ChatItem]) -> [TranscriptRow] {
        var rows: [TranscriptRow] = []
        var previousIsTool = false
        for (index, item) in items.enumerated() {
            // 사용자가 직접 실행한 명령은 묶지 않는다.
            let isTool = item.kind == .tool && item.tool != nil && item.tool?.name != ToolCall.shellName
            if isTool, previousIsTool, items[index - 1].agent == item.agent {
                rows[rows.count - 1].range = rows[rows.count - 1].range.lowerBound..<index + 1
            } else {
                rows.append(TranscriptRow(id: item.id, range: index..<index + 1))
            }
            previousIsTool = isTool
        }
        return rows
    }

    /// 한 요청의 마지막 답변인지. 작업 중인 답변은 아직 끝나지 않았다.
    static func endsAnswer(_ items: [ChatItem], _ index: Int, running: Bool) -> Bool {
        guard items[index].kind == .assistant else { return false }
        for item in items[(index + 1)...] {
            if item.kind == .user || item.tool?.name == ToolCall.shellName { return true }
            if item.kind == .assistant || item.kind == .tool { return false }
        }
        return !running
    }
}

/// 이어진 도구 실행 묶음. 접어 두고, 작업 중에는 지금 실행하는 것만 함께 보여 준다.
struct ToolGroup: View {
    let tools: [ToolCall]
    let live: Bool
    let session: Session
    @State private var expanded = false

    static func summary(_ tools: [ToolCall]) -> String {
        var names: [String] = [], counts: [String: Int] = [:]
        for tool in tools {
            let name = ToolRow.label(tool.name)
            if counts[name] == nil { names.append(name) }
            counts[name, default: 0] += 1
        }
        return names.map { "\($0) \(counts[$0]!)" }.joined(separator: " · ")
    }

    var body: some View {
        let failed = tools.count { $0.status == .failed }
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 16)
                    Text("도구 \(tools.count)개").fontWeight(.medium)
                    Text(Self.summary(tools)).foregroundStyle(.secondary).lineLimit(1)
                    if failed > 0 { Text("실패 \(failed)").foregroundStyle(.red) }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).font(.prose(12.5))
            if expanded {
                VStack(alignment: .leading, spacing: 8) { ForEach(tools, id: \.id) { ToolRow(tool: $0, session: session) } }.padding(.leading, 24)
            } else if live, let last = tools.last {
                ToolRow(tool: last, session: session).padding(.leading, 24)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// ProgressView는 AppKit 뷰라 지연 스택 안에서 자동 스크롤과 겹치면 레이아웃이 끝나지 않는다.
struct Spinner: View {
    private static let frames = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            Text(String(Self.frames[Int(context.date.timeIntervalSinceReferenceDate * 10) % Self.frames.count]))
                .font(.chat(12)).foregroundStyle(.secondary)
        }.frame(width: 12, height: 14).accessibilityLabel("작업 중")
    }
}

struct ItemView: View {
    let item: ChatItem
    let session: Session
    let canRevert: Bool
    let onRevert: (String) -> Void
    @State private var hovering = false

    /// 내가 보낸 말은 오른쪽, 에이전트의 답과 실행 결과는 왼쪽.
    private func bubble(_ prefix: String?, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if let prefix { Text(prefix).fontWeight(.bold).foregroundStyle(.secondary) }
            VStack(alignment: .trailing, spacing: 7) {
                if let files = item.attachments { AttachmentList(paths: files, session: session) }
                if !text.isEmpty { Text(text).font(prefix == nil ? .prose(13.5) : .chat(12.5)).textSelection(.enabled).lineSpacing(4) }
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 8)
        .background(Color.accentColor.opacity(item.pending == true ? 0.1 : 0.22), in: RoundedRectangle(cornerRadius: 13))
        .overlay(alignment: .bottomLeading) {
            if let tree = session.revertTree(for: item), hovering {
                IconButton("arrow.uturn.backward", "이 요청 전으로 파일 되돌리기…") { onRevert(tree) }
                    .disabled(!canRevert).offset(x: -30, y: -5)
            }
        }
        .frame(maxWidth: 640, alignment: .trailing)
        .padding(.leading, 60).padding(.top, 6)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(Rectangle()).onHover { hovering = $0 }
        .contextMenu {
            Button("복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            if let tree = session.revertTree(for: item) {
                Button("이 요청 전으로 파일 되돌리기…") { onRevert(tree) }.disabled(!canRevert)
            }
        }
    }

    var body: some View {
        switch item.kind {
        case .user:
            bubble(nil, item.text)
            if item.pending == true {
                Text("대기 중 · 다음 단계에서 전달됩니다").font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
            }
        case .assistant:
            MarkdownView(text: item.text).equatable().frame(maxWidth: 780, alignment: .leading)
        case .tool:
            if let tool = item.tool {
                if tool.name == ToolCall.shellName { bubble("$", tool.title) }
                if tool.name != ToolCall.shellName || tool.status != .done || !tool.output.isEmpty {
                    ToolRow(tool: tool, session: session).padding(.horizontal, 8).frame(maxWidth: 780, alignment: .leading)
                }
            }
        case .notice:
            Text(item.text).font(.prose(12.5)).foregroundStyle(.secondary).lineSpacing(3).textSelection(.enabled)
        case .error:
            Label { Text(item.text).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// 말풍선 안의 첨부. 누르면 오른쪽 패널에서 연다.
struct AttachmentList: View {
    let paths: [String]
    let session: Session
    var body: some View {
        ForEach(paths, id: \.self) { path in
            Button { session.openPath(path) } label: {
                if Attachments.isImage(path), let image = NSImage(contentsOfFile: path) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 220, maxHeight: 140).clipShape(RoundedRectangle(cornerRadius: 7))
                } else {
                    Label((path as NSString).lastPathComponent, systemImage: "doc").foregroundStyle(.secondary)
                }
            }.buttonStyle(.plain).help(path)
        }
    }
}

struct ToolRow: View {
    let tool: ToolCall
    let session: Session
    @State private var toggled = false
    @State private var showAll = false
    private var isShell: Bool { tool.name == ToolCall.shellName }
    /// 직접 실행한 명령은 결과를 바로 펼쳐 보여 준다.
    private var expanded: Bool { isShell != toggled }

    private var icon: String {
        switch tool.name {
        case "Bash", ToolCall.shellName: "terminal"
        case "Edit", "Write", "NotebookEdit": "pencil"
        case "Read": "doc.text"
        case "Grep", "Glob", "WebSearch", "ToolSearch": "magnifyingglass"
        case "WebFetch": "globe"
        case "AskUserQuestion": "questionmark.bubble"
        case "Task", "Agent": "person.2"
        default: "wrench.and.screwdriver"
        }
    }
    static func label(_ name: String) -> String {
        ["Bash": "실행", ToolCall.shellName: "$", "Edit": "수정", "Write": "작성", "Read": "읽기", "Grep": "검색", "Glob": "파일 찾기",
         "WebSearch": "웹 검색", "WebFetch": "웹 읽기", "AskUserQuestion": "질문", "ExitPlanMode": "계획"][name] ?? name
    }
    private static let maxLines = 60
    /// 도구에 넘긴 내용을 어떤 코드로 보여 줄지. 이름은 블록 머리에 적는다.
    static func code(_ name: String, path: String?, detail: String) -> (title: String, language: String) {
        switch name {
        case "Bash", ToolCall.shellName: return ("명령", "sh")
        case "Edit", "NotebookEdit": return ("변경", "diff")
        case "Write": return (path.map { ($0 as NSString).lastPathComponent } ?? "내용", path.map(CodeHTML.language(of:)) ?? "")
        default: return ("입력", detail.hasPrefix("{") ? "json" : "")
        }
    }
    private func cut(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard !showAll, lines.count > Self.maxLines else { return text }
        return (isShell ? lines.suffix(Self.maxLines) : lines.prefix(Self.maxLines)).joined(separator: "\n")
    }
    private var output: some View {
        let count = [tool.detail, tool.output].map { $0.components(separatedBy: "\n").count }.max() ?? 0
        let code = Self.code(tool.name, path: tool.filePath, detail: tool.detail)
        return VStack(alignment: .leading, spacing: 8) {
            if !showAll, count > Self.maxLines { Button("전체 \(count)줄 보기") { showAll = true }.buttonStyle(.link) }
            if !tool.detail.isEmpty { CodeBlock(language: code.language, text: cut(tool.detail), title: code.title, wraps: true) }
            if !tool.output.isEmpty {
                CodeBlock(language: tool.name == "Read" ? tool.filePath.map(CodeHTML.language(of:)) ?? "" : "", text: cut(tool.output), title: "결과", wraps: true)
            }
        }.padding(.leading, 24).padding(.top, 6)
    }
    private var title: String {
        tool.title.replacingOccurrences(of: session.folder.path + "/", with: "").replacingOccurrences(of: "\n", with: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { toggled.toggle() } label: {
                    HStack(spacing: 8) {
                        Group {
                            switch tool.status {
                            case .running: Spinner()
                            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                            case .done: Image(systemName: icon).foregroundStyle(.secondary)
                            }
                        }.frame(width: 16)
                        Text(isShell ? "실행 결과" : Self.label(tool.name)).font(.prose(12.5, weight: .medium))
                        Text(isShell ? "" : title).font(.chat(12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).rotationEffect(.degrees(expanded ? 90 : 0))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if let path = tool.filePath {
                    IconButton("arrow.up.forward.square", "파일 열기") {
                        session.openFile = Session.resolve(path, in: session.folder)
                        session.tab = .files
                    }
                }
            }.padding(.vertical, 1)
            if expanded, !(tool.detail + tool.output).isEmpty {
                output
            }
        }
    }
}

struct ApprovalCard: View {
    let request: ApprovalRequest
    let folder: String
    let respond: (ApprovalDecision) -> Void
    @State private var picked: [String: Set<String>] = [:]
    @State private var custom: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !request.questions.isEmpty { questions } else { permission }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.6)))
    }

    @ViewBuilder private var permission: some View {
        Label(request.plan != nil ? "이 계획대로 진행할까요?" : "\(request.toolName) 실행을 허용할까요?", systemImage: "hand.raised.fill")
            .font(.prose(13.5, weight: .semibold))
        if request.toolName != "Bash", request.plan == nil, !request.title.isEmpty {
            Text(request.title.replacingOccurrences(of: folder + "/", with: "")).font(.chat(12)).foregroundStyle(.secondary).textSelection(.enabled)
        }
        if let plan = request.plan {
            ScrollView { MarkdownView(text: plan).padding(.trailing, 12) }.frame(maxHeight: 340).fixedSize(horizontal: false, vertical: true)
        } else if !request.detail.isEmpty {
            let code = ToolRow.code(request.toolName, path: request.input["file_path"] as? String, detail: request.detail)
            CodeBlock(language: code.language, text: request.detail, title: code.title, maxHeight: 220)
        }
        HStack(spacing: 8) {
            Spacer()
            Button("거부") { respond(.deny) }
            if !request.suggestions.isEmpty {
                Button("이 세션에서 계속 허용") { respond(.allowForSession) }
            }
            Button(request.plan != nil ? "진행" : "허용") { respond(.allow) }.buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder private var questions: some View {
        ForEach(request.questions) { q in
            VStack(alignment: .leading, spacing: 6) {
                Text(q.text).fontWeight(.semibold)
                ForEach(q.options, id: \.label) { option in
                    let on = picked[q.id, default: []].contains(option.label)
                    Button {
                        if q.multiSelect { picked[q.id, default: []].formSymmetricDifference([option.label]) } else { picked[q.id] = [option.label]; custom[q.id] = "" }
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: q.multiSelect ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                                .foregroundStyle(on ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.label)
                                if !option.description.isEmpty { Text(option.description).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                TextField("직접 입력", text: Binding(get: { custom[q.id] ?? "" }, set: {
                    custom[q.id] = $0
                    if !$0.isEmpty, !q.multiSelect { picked[q.id] = [] }
                })).textFieldStyle(.roundedBorder)
            }
        }
        HStack {
            Spacer()
            Button("건너뛰기") { respond(.deny) }
            Button("답변 보내기") {
                respond(.answers(Dictionary(request.questions.map { ($0.text, answer($0)) }, uniquingKeysWith: { $1 })))
            }.buttonStyle(.borderedProminent).disabled(request.questions.contains { answer($0).isEmpty })
        }
    }

    private func answer(_ q: Question) -> String {
        let labels = q.options.map(\.label).filter { picked[q.id, default: []].contains($0) }
        return (labels + [custom[q.id] ?? ""]).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

struct UsageMenu: View {
    let session: Session
    let usage: Usage
    @ObservedObject private var limits = UsageLimits.shared

    var body: some View {
        let percent = usage.fraction.map { Int(($0 * 100).rounded()) }
        Menu {
            Text("컨텍스트 \(usage.context.formatted())" + (usage.window.map { " / \($0.formatted())" } ?? "") + " 토큰")
            Text("이 세션 \(usage.cost.formatted(.currency(code: "USD").precision(.fractionLength(2)))) (API 요금으로 환산)")
            if session.record.agent == .claude, !limits.windows.isEmpty {
                Divider()
                ForEach(limits.windows, id: \.name) { window in
                    Text("\(window.name) \(Int((window.utilization * 100).rounded()))% 사용" + (window.resetsAt.map { " · \($0.formatted(date: .abbreviated, time: .shortened)) 초기화" } ?? ""))
                }
            }
            if session.record.agent == .claude, session.record.closedAt == nil {
                Divider()
                Button("대화 압축 (/compact)") { session.compact() }.disabled(session.isRunning)
            }
        } label: { Text(percent.map { "컨텍스트 \($0)%" } ?? "\(usage.context / 1000)k 토큰") }
            .menuStyle(.borderlessButton).fixedSize().foregroundStyle((percent ?? 0) >= 80 ? .orange : .secondary).help("컨텍스트와 사용량")
    }
}

/// 폭이 모자라면 다음 줄로 넘기고, 마지막 뷰(사용량·중단·보내기)는 오른쪽 끝에 둔다.
struct ComposerBar: Layout {
    var spacing: CGFloat = 8

    static func rows(_ widths: [CGFloat], spacing: CGFloat, available: CGFloat) -> [[Int]] {
        var rows: [[Int]] = [[]], used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            if !rows[rows.count - 1].isEmpty, used + spacing + width > available { rows.append([]); used = 0 }
            used += (rows[rows.count - 1].isEmpty ? 0 : spacing) + width
            rows[rows.count - 1].append(index)
        }
        return rows
    }

    private func measure(_ subviews: Subviews, _ width: CGFloat) -> (sizes: [CGSize], rows: [[Int]], heights: [CGFloat]) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let rows = Self.rows(sizes.map(\.width), spacing: spacing, available: width)
        return (sizes, rows, rows.map { $0.map { sizes[$0].height }.max() ?? 0 })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (sizes, rows, heights) = measure(subviews, proposal.width ?? .infinity)
        let ideal = rows.map { $0.reduce(0) { $0 + sizes[$1].width } + CGFloat($0.count - 1) * spacing }.max() ?? 0
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        return CGSize(width: width, height: heights.reduce(0, +) + CGFloat(rows.count - 1) * 5)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (sizes, rows, heights) = measure(subviews, bounds.width)
        var y = bounds.minY
        for (row, height) in zip(rows, heights) {
            var x = bounds.minX
            for index in row {
                if index == subviews.count - 1 { x = max(x, bounds.maxX - sizes[index].width) }
                subviews[index].place(at: CGPoint(x: x, y: y + height / 2), anchor: .leading, proposal: .init(sizes[index]))
                x += sizes[index].width + spacing
            }
            y += height + 5
        }
    }
}

struct Composer: View {
    @ObservedObject var session: Session
    let store: Store
    @State private var height: CGFloat = 22

    private var suggestions: [(command: String, hint: String)] {
        guard session.draft.hasPrefix("/"), !session.isRunning else { return [] }
        return Command.suggestions.filter { $0.command.hasPrefix(session.draft) && $0.command != session.draft }
    }

    private func handleKey(_ key: ComposerTextView.Key) -> Bool {
        switch key {
        case .up: return session.recallHistory(-1)
        case .down: return session.recallHistory(1)
        case .tab:
            if let first = suggestions.first { session.draft = first.command }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(suggestions, id: \.command) { item in
                        Button { session.draft = item.command } label: {
                            HStack { Text(item.command).frame(width: 90, alignment: .leading); Text(item.hint).foregroundStyle(.secondary); Spacer() }
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(.bottom, 2)
                Divider()
            }
            if !session.comments.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(session.comments) { comment in
                        HStack(spacing: 6) {
                            Image(systemName: "text.bubble").foregroundStyle(.secondary)
                            Text(comment.place).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).layoutPriority(-1)
                            Text(comment.text).lineLimit(1)
                            Spacer(minLength: 0)
                            IconButton("xmark", "코멘트 지우기") { session.comments.removeAll { $0.id == comment.id } }
                        }.font(.chat(11.5))
                    }
                }
            }
            if !session.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) { ForEach(session.attachments, content: chip) } }
            }
            HStack(alignment: .top, spacing: 8) {
                Text(session.draft.hasPrefix("!") ? "$" : "❯").fontWeight(.bold).foregroundStyle(session.record.agent.tint)
                ZStack(alignment: .topLeading) {
                    ComposerTextView(text: $session.draft, height: $height, onSubmit: session.submit, onKey: handleKey) { pasteboard in
                        let items = Attachments.read(pasteboard, storage: session.attachmentFolder)
                        session.attach(items)
                        return !items.isEmpty
                    }
                        .frame(height: min(max(height, 18), 200))
                    if session.draft.isEmpty {
                        Text(session.isRunning ? "멈추지 않고 추가로 지시할 수 있습니다" : "\(session.record.agent.name)에게 요청 · !명령 · /help").foregroundStyle(.tertiary).allowsHitTesting(false)
                    }
                }
            }
            ComposerBar {
                IconButton("plus", "이미지·파일 첨부", action: chooseFiles)
                folderMenu
                agentMenu
                modeMenu
                HStack(spacing: 10) {
                    if let usage = session.usage, usage.context > 0 { UsageMenu(session: session, usage: usage) }
                    if session.isRunning {
                        Button(action: interrupt) { Label("중단", systemImage: "stop.fill") }
                            .buttonStyle(.borderless).keyboardShortcut(.escape, modifiers: []).help("중단 (Esc)")
                    }
                    IconButton("return", (session.isRunning ? "추가 지시 보내기" : "보내기") + (Preferences.sendsWithCommand ? " (⌘Return)" : " (Return)"), action: session.submit)
                        .disabled(session.isReverting || session.attachments.isEmpty && session.comments.isEmpty && session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.font(.chat(11.5))
        }
        .padding(11)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.16)))
    }

    private func chip(_ item: Attachment) -> some View {
        HStack(spacing: 6) {
            if item.isImage, let image = NSImage(contentsOf: item.url) {
                Image(nsImage: image).resizable().scaledToFill().frame(width: 26, height: 26).clipShape(RoundedRectangle(cornerRadius: 4))
            } else { Image(systemName: "doc").foregroundStyle(.secondary) }
            Text(item.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
            Button { session.detach(item) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("첨부 빼기").accessibilityLabel("첨부 빼기")
        }
        .font(.system(size: 11.5)).padding(.horizontal, 7).padding(.vertical, 4)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
    }

    private func interrupt() {
        // Esc 단축키가 터미널의 vim 등에서 누른 Esc까지 가로채지 않게 그대로 넘긴다.
        if NSApp.currentEvent?.type == .keyDown, let terminal = NSApp.keyWindow?.firstResponder as? AgentTerminalView {
            terminal.send(data: [0x1B][...])
        } else { session.interrupt() }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "첨부"
        if panel.runModal() == .OK { session.attach(files: panel.urls) }
    }

    private var folderMenu: some View {
        Menu {
            ForEach(store.recentFolders.prefix(8), id: \.self) { path in
                Button((path as NSString).abbreviatingWithTildeInPath) { session.move(to: URL(fileURLWithPath: path)) }
            }
            Divider()
            Button("폴더 열기…") { if let url = store.chooseFolder() { session.move(to: url) } }
        } label: { Text(session.folder.path == NSHomeDirectory() ? "~" : session.folder.lastPathComponent) }
            .menuStyle(.borderlessButton).fixedSize().disabled(session.isRunning).help("프로젝트 폴더: \(session.folder.path)")
    }

    /// 에이전트와 모델을 한 메뉴에서 바꾼다.
    private var agentMenu: some View {
        let record = session.record
        let model = record.agent.models.first { $0.id == record.model }?.label ?? record.model
        return Menu {
            Picker("에이전트", selection: Binding(get: { record.agent }, set: { session.switchAgent($0) })) {
                ForEach(AgentKind.allCases) { Text($0.isInstalled ? $0.name : "\($0.name) (설치 필요)").tag($0) }
            }.pickerStyle(.inline)
            Picker("모델", selection: $session.record.model) {
                ForEach(record.agent.models) { Text($0.label).tag($0.id) }
                if !record.agent.models.contains(where: { $0.id == record.model }) { Text(record.model).tag(record.model) }
            }.pickerStyle(.inline)
        } label: { Text(record.model.isEmpty ? record.agent.name : "\(record.agent.name) · \(model)") }
            .menuStyle(.borderlessButton).fixedSize().disabled(session.isRunning).help("에이전트와 모델")
    }

    private var modeMenu: some View {
        let modes = session.record.agent.modes
        return Menu {
            Picker("모드", selection: $session.record.mode) {
                ForEach(modes) { Text("\($0.label) — \($0.hint)").tag($0.id) }
            }.pickerStyle(.inline).labelsHidden()
        } label: { Text(modes.first { $0.id == session.record.mode }?.label ?? session.record.mode) }
            .menuStyle(.borderlessButton).fixedSize().disabled(session.isRunning).help("권한 모드")
    }
}

/// 한글 조합 중 Return이 글자를 자르거나 두 번 전송하지 않도록 NSTextView를 직접 쓴다.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let onSubmit: () -> Void
    enum Key { case up, down, tab }
    let onKey: (Key) -> Bool
    /// 붙여넣거나 끌어온 파일·이미지를 처리했으면 true
    let onAttach: (NSPasteboard) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        let view = AttachingTextView(frame: .zero)
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.onSend = { [weak view, weak coordinator = context.coordinator] in
            guard let view, let coordinator else { return }
            coordinator.parent.text = view.string
            coordinator.parent.onSubmit()
        }
        view.onAttach = { [weak coordinator = context.coordinator] in coordinator?.parent.onAttach($0) ?? false }
        scroll.documentView = view
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.font = .monospacedSystemFont(ofSize: Preferences.chatFont, weight: .regular)
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.setAccessibilityLabel("메시지 입력")
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let view = scroll.documentView as! NSTextView
        if view.string != text, !view.hasMarkedText() {
            view.string = text
            view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.measure(view)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        init(_ parent: ComposerTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            measure(view)
        }
        func measure(_ view: NSTextView) {
            guard let layout = view.layoutManager, let container = view.textContainer else { return }
            layout.ensureLayout(for: container)
            let height = layout.usedRect(for: container).height
            DispatchQueue.main.async { if self.parent.height != height { self.parent.height = height } }
        }
        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): return parent.onKey(.up)
            case #selector(NSResponder.moveDown(_:)): return parent.onKey(.down)
            case #selector(NSResponder.insertTab(_:)): return parent.onKey(.tab)
            case #selector(NSResponder.insertNewline(_:)): break
            default: return false
            }
            if Preferences.sendsWithCommand || NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                view.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.text = view.string
                parent.onSubmit()
            }
            return true
        }
    }
}

/// 글자가 아닌 것(파일, 화면 캡처)을 붙여넣거나 끌어오면 첨부로 넘긴다.
final class AttachingTextView: NSTextView {
    var onAttach: ((NSPasteboard) -> Bool)?
    var onSend: (() -> Void)?

    /// ⌘Return은 설정과 관계없이 항상 보낸다.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard [36, 76].contains(event.keyCode), event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        // 한글은 마지막 글자가 조합 중일 수 있으므로 먼저 확정한다.
        if hasMarkedText() { unmarkText(); inputContext?.discardMarkedText() }
        onSend?()
        return true
    }

    // 이미지뿐인 클립보드에서도 붙여넣기 메뉴가 켜지게 한다.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { super.readablePasteboardTypes + [.fileURL, .png, .tiff] }

    override func paste(_ sender: Any?) {
        if onAttach?(.general) != true { pasteAsPlainText(sender) }
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onAttach?(sender.draggingPasteboard) == true || super.performDragOperation(sender)
    }
}
