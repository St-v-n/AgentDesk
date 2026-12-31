import SwiftTerm
import SwiftUI

/// 세션마다 하나씩 두는 실제 터미널. 탭을 옮겨도 계속 실행된다.
@MainActor
final class TerminalModel: ObservableObject {
    let view: AgentTerminalView
    let folder: URL
    @Published var exited = false
    private(set) var succeeded = false

    /// command를 주면 셸 대신 그 명령만 실행하고 끝난다.
    init(folder: URL, command: String? = nil, onLink: @escaping (URL) -> Void) {
        self.folder = folder
        view = AgentTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.font = .monospacedSystemFont(ofSize: Preferences.codeFont, weight: .regular)
        applyColors()
        view.onLink = onLink
        view.onExit = { [weak self] in self?.succeeded = $0 == 0; self?.exited = true }
        var env = ShellEnvironment.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "AgentDesk"
        // Finder에서 연 앱에는 LANG이 없어 한글이 깨진다.
        if env["LANG"] == nil, env["LC_ALL"] == nil { env["LANG"] = "en_US.UTF-8" }
        env["PWD"] = folder.path
        let shell = env["SHELL"] ?? "/bin/zsh"
        if let command {
            view.startProcess(executable: "/bin/bash", args: ["-c", command], environment: env.map { "\($0.key)=\($0.value)" }, currentDirectory: folder.path)
            return
        }
        view.startProcess(executable: shell, args: [], environment: env.map { "\($0.key)=\($0.value)" },
                          execName: "-" + (shell as NSString).lastPathComponent, currentDirectory: folder.path)
    }

    func applyColors() {
        view.nativeBackgroundColor = .textBackgroundColor
        view.nativeForegroundColor = .textColor
    }

    /// 셸이 아닌 명령(개발 서버, vim 등)이 앞에서 실행 중인지
    var isBusy: Bool {
        guard !exited, let process = view.process, process.running, process.childfd >= 0 else { return false }
        let group = tcgetpgrp(process.childfd)
        return group > 0 && group != process.shellPid
    }

    func terminate() {
        guard !exited, let process = view.process, process.shellPid > 0 else { return }
        // 앞에서 실행 중인 명령까지 창을 닫을 때처럼 끝낸다.
        let group = process.childfd >= 0 ? tcgetpgrp(process.childfd) : -1
        if group > 0, group != process.shellPid { kill(-group, SIGHUP) }
        kill(-process.shellPid, SIGHUP)
        view.terminate()
        exited = true
    }
}

final class AgentTerminalView: LocalProcessTerminalView {
    var onLink: ((URL) -> Void)?
    var onExit: ((Int32?) -> Void)?

    override func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        // 터미널 출력은 믿을 수 없으므로 웹 주소만 연다.
        if let url = URL(string: request.link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") { onLink?(url) }
    }
    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        super.processTerminated(source, exitCode: exitCode)
        onExit?(exitCode)
    }
}

struct TerminalHost: NSViewRepresentable {
    let model: TerminalModel
    func makeNSView(context: Context) -> AgentTerminalView {
        DispatchQueue.main.async { [view = model.view] in view.window?.makeFirstResponder(view) }
        return model.view
    }
    func updateNSView(_ view: AgentTerminalView, context: Context) {}
}

struct TerminalPane: View {
    @ObservedObject var session: Session
    var body: some View {
        if let terminal = session.terminal {
            TerminalContent(session: session, terminal: terminal).id(ObjectIdentifier(terminal))
        } else if session.record.closedAt != nil {
            EmptyState(icon: "terminal", title: "닫은 세션입니다", message: "세션을 다시 열면 터미널을 쓸 수 있습니다.") {}
        } else {
            Color.clear.onAppear { session.openTerminal() }
        }
    }
}

private struct TerminalContent: View {
    @ObservedObject var session: Session
    @ObservedObject var terminal: TerminalModel
    @AppStorage(Preferences.Key.codeFont) private var codeFont = Preferences.defaultCodeFont
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text((terminal.folder.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 4)
                if terminal.exited { Text("종료됨").foregroundStyle(.secondary) }
                IconButton("text.bubble", "선택한 내용을 입력창에 넣기") {
                    guard let text = terminal.view.getSelection(), !text.isEmpty else { NSSound.beep(); return }
                    session.quote(text)
                }
                IconButton("arrow.clockwise", "터미널 새로 시작") { session.openTerminal(restart: true) }
            }.padding(.horizontal, 10).padding(.vertical, 3)
            Divider()
            TerminalHost(model: terminal).padding(.leading, 6).background(Color(nsColor: .textBackgroundColor))
                .onChange(of: codeFont) { terminal.view.font = .monospacedSystemFont(ofSize: Preferences.codeFont, weight: .regular) }
                .onChange(of: colorScheme) { terminal.applyColors() }
        }
    }
}
