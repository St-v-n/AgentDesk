import Foundation

/// Finder에서 실행한 앱은 PATH가 거의 비어 있으므로 로그인 셸의 PATH를 가져온다.
enum ShellEnvironment {
    static let environment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        for key in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SSE_PORT"] {
            env[key] = nil
        }
        let home = NSHomeDirectory()
        var parts = loginShellPath().split(separator: ":").map(String.init)
        parts += (env["PATH"] ?? "").split(separator: ":").map(String.init)
        parts += ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        env["PATH"] = parts.filter { seen.insert($0).inserted }.joined(separator: ":")
        return env
    }()

    static func find(_ name: String) -> String? {
        for dir in (environment["PATH"] ?? "").split(separator: ":") {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    private static func loginShellPath() -> String {
        let marker = "__AGENTDESK_PATH__"
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let result = run(shell, ["-lic", "printf '\(marker)%s\(marker)' \"$PATH\""], environment: nil, timeout: 5)
        let pieces = result.output.components(separatedBy: marker)
        guard pieces.count >= 3, !pieces[1].contains(" ") || pieces[1].contains(":") else { return "" }
        return pieces[1]
    }

    struct Result { var status: Int32; var output: String }

    /// 동기 실행. 메인 스레드에서 오래 걸리는 명령에 쓰지 말 것.
    static func run(_ path: String, _ args: [String], environment: [String: String]?,
                    directory: URL? = nil, input: URL? = nil, timeout: TimeInterval) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = directory }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = input.flatMap { try? FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
        do { try process.run() } catch { return Result(status: -1, output: "") }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

/// stdout을 줄 단위로 넘겨주는 장기 실행 프로세스. 콜백은 메인 스레드에서 순서대로 불린다.
final class LineProcess {
    private let process = Process()
    private let input = Pipe()
    private let writeQueue = DispatchQueue(label: "agentdesk.stdin")
    private let stateQueue = DispatchQueue(label: "agentdesk.stdout")
    private var buffer = Data()
    private var errorTail = Data()
    private var finished = false
    private let onLine: (String) -> Void
    private let onExit: (Int32, String) -> Void

    init(executable: String, arguments: [String], directory: URL,
         onLine: @escaping (String) -> Void, onExit: @escaping (Int32, String) -> Void) throws {
        self.onLine = onLine
        self.onExit = onExit
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ShellEnvironment.environment
        let out = Pipe(), err = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = err

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            self?.stateQueue.async { data.isEmpty ? self?.finish() : self?.consume(data) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.stateQueue.async {
                guard let self else { return }
                self.errorTail = (self.errorTail + data).suffix(4000)
            }
        }
        // 손자 프로세스가 stdout을 붙잡고 있어도 종료를 알 수 있게 한다.
        process.terminationHandler = { [weak self] _ in
            self?.stateQueue.asyncAfter(deadline: .now() + 0.7) { self?.finish() }
        }
        try process.run()
    }

    func write(_ text: String) {
        writeQueue.async { [input] in
            try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        }
    }
    func closeInput() {
        writeQueue.async { [input] in try? input.fileHandleForWriting.close() }
    }
    func interrupt() { if process.isRunning { process.interrupt() } }
    func terminate() { if process.isRunning { process.terminate() } }
    /// 셸이 띄운 자식까지 멈춘다. 별도 프로세스 그룹일 때만 그룹에 신호를 보낸다.
    func signalGroup(_ signal: Int32) {
        let pid = process.processIdentifier
        guard process.isRunning, pid > 0 else { return }
        kill(getpgid(pid) == pid ? -pid : pid, signal)
    }

    private func consume(_ data: Data) {
        guard !finished else { return }
        buffer.append(data)
        var lines: [String] = []
        var start = buffer.startIndex
        while let newline = buffer[start...].firstIndex(of: 0x0A) {
            if newline > start { lines.append(String(decoding: buffer[start..<newline], as: UTF8.self)) }
            start = buffer.index(after: newline)
        }
        buffer = Data(buffer[start...])
        guard !lines.isEmpty else { return }
        DispatchQueue.main.async { [onLine] in lines.forEach(onLine) }
    }

    private func finish() {
        guard !finished else { return }
        if !buffer.isEmpty { consume(Data([0x0A])) }
        finished = true
        process.waitUntilExit()
        let status = process.terminationStatus
        let message = String(decoding: errorTail, as: UTF8.self)
        DispatchQueue.main.async { [onExit] in onExit(status, message) }
    }
}

func parseJSON(_ line: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
}

func encodeJSON(_ object: Any, pretty: Bool = false) -> String {
    let options: JSONSerialization.WritingOptions = pretty
        ? [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys] : [.withoutEscapingSlashes]
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: options) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}
