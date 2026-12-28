import AppKit

/// The person's own Claude Code, found as their shell finds it, and what a
/// conversation is started with: the arguments and the prompt the panel adds.
enum ClaudeCode {
    /// The program, and the PATH the person's shell has, which the agent's
    /// own commands need to find `uv`, `node` and the rest.
    typealias Located = AgentProgram

    /// `AAW_AGENT` names a program to run in Claude Code's place, for a
    /// scripted run or a test.
    static let override = "AAW_AGENT"

    /// Where the person's login shell finds `claude`, asked once; nil when
    /// it finds none. An app opened from the Finder has a bare PATH, so the
    /// shell is asked for its own.
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> Located? {
        AgentPrograms.locate(name: "claude", override: override, usual: { home in
            ["\(home)/.claude/local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
                + AgentPrograms.nvm("claude", home: home)
        }, environment: environment)
    }

    /// The copy whose version is highest, the first of equals; one that
    /// gives no version counts below any that does.
    static func newest(_ found: [Located], version: (Located) -> [Int]?) -> Located? {
        AgentPrograms.newest(found, version: version)
    }

    /// The version in what `claude --version` printed, "2.1.312 (Claude
    /// Code)" as [2, 1, 312], or nil.
    static func version(_ text: String) -> [Int]? {
        AgentPrograms.version(text)
    }

    /// The arguments of a conversation's process: one message in and each
    /// event out as a line of JSON, the text as it streams, approvals asked
    /// over the same pipe in Claude Code's auto mode, which decides most
    /// actions by itself as in the person's terminal sessions, resumed by
    /// ID or started under one the panel chose, the workspace attached, and
    /// the panel's own instructions added to Claude Code's prompt.
    static func arguments(resume: String?, sessionID: String, workspace: URL?, prompt: String) -> [String] {
        var arguments = [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--permission-mode", "auto", "--permission-prompt-tool", "stdio",
        ]
        if let resume { arguments += ["--resume", resume] } else { arguments += ["--session-id", sessionID] }
        if let workspace { arguments += ["--add-dir", workspace.path] }
        arguments += ["--append-system-prompt", prompt]
        return arguments
    }

    /// What the panel tells the agent, in the words Claude Code is given
    /// them; `AgentPrompt` writes them for either agent.
    static func prompt(project: URL, dawOnPath: Bool, workspace: URL?, workspaceText: String?) -> String {
        AgentPrompt.text(project: project, dawOnPath: dawOnPath, workspace: workspace,
                         workspaceText: workspaceText, kind: .claudeCode)
    }

    /// The workspace's instruction files as one text, for a project that is
    /// not under the workspace: the root `AGENTS.md` and the person's two
    /// files, each under its path.
    static func workspaceText(_ workspace: URL) -> String {
        var parts: [String] = []
        for name in ["AGENTS.md", ".claude/rules/instructions.md", ".claude/rules/taste.md"] {
            let file = workspace.appendingPathComponent(name)
            if let text = try? String(contentsOf: file, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("## \(file.path)\n\n\(text)")
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// The checkout that stands in for the workspace: where the root
    /// `AGENTS.md`, the person's instructions and the skills for every
    /// project are. `AAWCheckout` in the bundle's Info.plist, which
    /// build.sh writes; else the folder above the project that has an
    /// `AGENTS.md` and a `.claude` folder, for a build that is no bundle.
    static func workspace(project: URL, bundle: Bundle = .main) -> URL? {
        if let path = bundle.object(forInfoDictionaryKey: "AAWCheckout") as? String, !path.isEmpty,
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        var folder = project.standardizedFileURL
        while folder.path != "/" {
            folder = folder.deletingLastPathComponent()
            let has = { (name: String) in FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
            if has("AGENTS.md"), has(".claude") { return folder }
        }
        return nil
    }

    /// Whether a project's folder is under the workspace.
    static func isUnder(_ project: URL, workspace: URL) -> Bool {
        let (p, w) = (project.standardizedFileURL.path, workspace.standardizedFileURL.path)
        return p == w || p.hasPrefix(w + "/")
    }
}

/// One running conversation: Claude Code as a process in the project's
/// folder, given messages and approvals on its input and read as lines of
/// JSON from its output, each handed to the panel on the main thread.
final class AgentProcess: @unchecked Sendable {
    private let process = Process()
    private let input: Pipe
    private let output = Pipe()
    private let errors = Pipe()
    private var buffer = Data()
    private var said = Data()
    private let lock = NSLock()
    private var ended = false

    /// Called with each line of JSON the process prints, on the main thread.
    private let onEvent: @MainActor ([String: Any]) -> Void
    /// Called when the process ends, with its status and what it wrote on
    /// stderr, on the main thread.
    private let onExit: @MainActor (Int32, String) -> Void

    var isRunning: Bool { process.isRunning }

    /// Whether the process is given messages on its input. One that takes
    /// its turn in its arguments is given nothing, so that it never waits
    /// for input it would otherwise read.
    private let takesInput: Bool

    init(executable: URL, arguments: [String], folder: URL, environment: [String: String], input takesInput: Bool = true,
         onEvent: @escaping @MainActor ([String: Any]) -> Void, onExit: @escaping @MainActor (Int32, String) -> Void) throws {
        input = Pipe()
        self.takesInput = takesInput
        self.onEvent = onEvent
        self.onExit = onExit
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = environment
        process.standardInput = takesInput ? input : FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            let said = String(decoding: self.lock.withLock { self.said }, as: UTF8.self)
            let status = process.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.onExit(status, said) }
            }
        }
        try process.run()
        // Each pipe is read on a thread of its own until its end, rather
        // than by a readability handler: a handler left at a pipe's end
        // keeps the file-handle monitoring spinning, which starved other
        // reads in the tests.
        let out = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                let data = out.availableData
                guard !data.isEmpty, let self else { return }
                self.took(data)
            }
        }
        let err = errors.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                let data = err.availableData
                guard !data.isEmpty, let self else { return }
                self.lock.withLock {
                    self.said.append(data)
                    if self.said.count > 64 * 1024 { self.said = self.said.suffix(32 * 1024) }
                }
            }
        }
    }

    /// Output as it arrives, cut into lines; a part of a line waits for the rest.
    private func took(_ data: Data) {
        var lines: [Data] = []
        lock.withLock {
            buffer.append(data)
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(buffer.subdata(in: buffer.startIndex..<newline))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
        }
        for line in lines where !line.isEmpty {
            // Parsed on the main thread: the parsed object is not Sendable,
            // and a line of JSON is small.
            DispatchQueue.main.async { [onEvent] in
                MainActor.assumeIsolated {
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
                    onEvent(object)
                }
            }
        }
    }

    /// Writes one object as a line of JSON to the process.
    func send(_ object: [String: Any]) {
        guard takesInput, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(UInt8(ascii: "\n"))
        lock.withLock {
            guard !ended else { return }
            do { try input.fileHandleForWriting.write(contentsOf: data) } catch { ended = true }
        }
    }

    /// Closes the input, after which the process ends by itself once its
    /// turn is over; one still running a while later is stopped.
    func end(grace: Double = 3) {
        lock.withLock {
            guard !ended else { return }
            ended = true
            try? input.fileHandleForWriting.close()
        }
        let process = process
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) {
            if process.isRunning { process.terminate() }
        }
    }

    /// How long a process stopped by `kill` is given to end on its own
    /// before it is ended for it.
    static let graceSeconds = 1.5

    /// Stops the process now: SIGTERM first, so an agent closes its own
    /// record of the turn, and SIGKILL if it is still there a moment
    /// later. The second signal is the point of this. A `codex exec` turn
    /// has been seen to outlive the app that sent it by about an hour,
    /// going on editing the song with no window open and nothing left to
    /// stop it, while the cell it was for read `interrupted` — the one way
    /// a turn can both spend the person's money and change their song
    /// after the app has told them it is gone.
    func kill() {
        lock.withLock { ended = true }
        try? input.fileHandleForWriting.close()
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date() + Self.graceSeconds
        while process.isRunning, Date() < deadline { usleep(20_000) }
        guard process.isRunning else { return }
        Darwin.kill(process.processIdentifier, SIGKILL)
    }
}

/// The Claude Code backend: one process for a whole conversation, given
/// each message on its input and read as lines of JSON, which it turns into
/// the events every backend speaks. The panel sees no Claude Code JSON.
@MainActor
final class ClaudeBackend: AgentBackend {
    let thread: String
    let folder: URL

    private let onEvent: @MainActor (AgentEvent) -> Void
    private var process: AgentProcess?
    /// The messages whose text streamed, so that the whole message that
    /// follows is not said twice.
    private var streamed: Set<String> = []
    /// The text of the block streaming now, which closes the message.
    private var streaming: String?

    var isRunning: Bool { process?.isRunning ?? false }

    init(_ setup: AgentStart, onEvent: @escaping @MainActor (AgentEvent) -> Void) throws {
        self.onEvent = onEvent
        thread = setup.thread
        folder = setup.folder
        let arguments = ClaudeCode.arguments(resume: setup.resume, sessionID: setup.thread,
                                             workspace: setup.workspace, prompt: setup.prompt)
        process = try AgentProcess(
            executable: setup.program.executable, arguments: arguments, folder: setup.folder,
            environment: setup.environment,
            onEvent: { [weak self] event in self?.took(event) },
            onExit: { [weak self] status, said in self?.onEvent(.exited(status: status, said: said)) }
        )
        // The handshake the stream-json input expects before its first
        // message, whose answer lists the commands.
        process?.send(["type": "control_request", "request_id": "init", "request": ["subtype": "initialize"]])
    }

    func send(_ message: AgentMessage) {
        let content = AgentAttachments.content(text: message.text, attachments: message.attachments)
        process?.send(["type": "user", "message": ["role": "user", "content": content]])
    }

    func answer(_ request: String, _ response: [String: Any]) {
        process?.send(["type": "control_response", "response": ["subtype": "success", "request_id": request, "response": response]])
    }

    func stop() {
        process?.send(["type": "control_request", "request_id": "stop-\(UUID().uuidString)", "request": ["subtype": "interrupt"]])
    }

    func end() {
        process?.end()
        process = nil
    }

    // MARK: What the process says

    private func took(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "stream_event":
            guard let inner = event["event"] as? [String: Any] else { return }
            switch inner["type"] as? String {
            case "content_block_start":
                guard (inner["content_block"] as? [String: Any])?["type"] as? String == "text" else { return }
                streaming = ""
                if let message = event["api_message_id"] as? String { streamed.insert(message) }
                onEvent(.said(text: "", final: false))
            case "content_block_delta":
                guard let delta = inner["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String, streaming != nil else { return }
                streaming? += text
                onEvent(.said(text: text, final: false))
            case "content_block_stop":
                guard let text = streaming else { return }
                streaming = nil
                onEvent(.said(text: text, final: true))
            default:
                break
            }
        case "assistant":
            guard let message = event["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] else { return }
            let id = message["id"] as? String
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    // Streamed already, unless the stream gave nothing.
                    if let id, streamed.contains(id) { continue }
                    if let text = block["text"] as? String, !text.isEmpty { onEvent(.said(text: text, final: true)) }
                case "tool_use":
                    // Questions and plans are drawn from their request.
                    guard let name = block["name"] as? String, !AgentPanel.asksThePerson.contains(name) else { continue }
                    let input = block["input"] as? [String: Any] ?? [:]
                    let summary = ClaudeTranscripts.shortened(ClaudeTranscripts.toolSummary(name: name, input: input), folder: folder)
                    onEvent(.activity(use: block["id"] as? String ?? "", name: name, summary: summary,
                                      step: AgentActivity.step(name: name, input: input)))
                default:
                    break
                }
            }
        case "user":
            guard let message = event["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] else { return }
            for block in blocks where block["type"] as? String == "tool_result" {
                guard let use = block["tool_use_id"] as? String else { continue }
                let text: String
                if let string = block["content"] as? String {
                    text = string
                } else if let parts = block["content"] as? [[String: Any]] {
                    text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                } else {
                    text = ""
                }
                onEvent(.finished(use: use, output: text, ok: !(block["is_error"] as? Bool ?? false)))
            }
        case "control_response":
            // The handshake's answer: the commands the engine runs by name.
            guard let response = event["response"] as? [String: Any], response["request_id"] as? String == "init" else { return }
            let inner = response["response"] as? [String: Any]
            let list = (inner?["commands"] as? [[String: Any]]).map { $0.compactMap(AgentCommand.init) }
            onEvent(.ready(commands: list))
        case "control_request":
            guard let request = event["request"] as? [String: Any], let id = event["request_id"] as? String else { return }
            if request["subtype"] as? String == "can_use_tool", let tool = request["tool_name"] as? String {
                onEvent(.asks(request: id, tool: tool, input: request["input"] as? [String: Any] ?? [:]))
            } else {
                // Said in the conversation, never dropped silently.
                let what = (request["subtype"] as? String) ?? "something"
                process?.send(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "The AAW panel does not answer this request."]])
                onEvent(.note("The agent asked the panel for \(what), which the panel does not answer; it was told so."))
            }
        case "result":
            streaming = nil
            if event["is_error"] as? Bool == true {
                onEvent(.ended(error: (event["result"] as? String) ?? (event["subtype"] as? String) ?? "error"))
            } else {
                onEvent(.ended(error: nil))
            }
        default:
            break
        }
    }
}
