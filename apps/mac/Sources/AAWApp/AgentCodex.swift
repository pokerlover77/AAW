import AppKit

/// The person's own Codex CLI, found as their shell finds it, and what a
/// turn is started with. Codex holds no process for a conversation: `codex
/// exec` is one turn, and a conversation goes on by resuming its thread, so
/// the backend starts a process a turn and keeps the thread Codex gave it.
enum CodexCLI {
    /// `AAW_CODEX` names a program to run in Codex's place, for a scripted
    /// run or a test, as `AAW_AGENT` does for Claude Code.
    static let override = "AAW_CODEX"

    /// The model Codex runs and how hard it thinks, as Settings › Agent
    /// keeps them. An empty choice is Codex's own: the panel then passes
    /// neither and `~/.codex/config.toml` decides, which is where a person
    /// who sets one model for everything already keeps it.
    static let modelKey = "agent.codex.model"
    static let effortKey = "agent.codex.effort"
    /// `AAW_CODEX_MODEL` and `AAW_CODEX_EFFORT` set them for a scripted run
    /// or a test, over the choice in Settings, as `AAW_AGENT_KIND` does for
    /// the agent itself.
    static let modelOverride = "AAW_CODEX_MODEL"
    static let effortOverride = "AAW_CODEX_EFFORT"

    /// The efforts Codex takes, least first. "" is its own config's.
    static let efforts = ["", "minimal", "low", "medium", "high", "xhigh"]

    /// The model, or nil for Codex's own choice.
    static func model(environment: [String: String] = ProcessInfo.processInfo.environment,
                      defaults: UserDefaults = .standard) -> String? {
        chosen(environment[modelOverride] ?? defaults.string(forKey: modelKey))
    }

    /// The reasoning effort, or nil for Codex's own choice. A word Codex
    /// does not take is left out rather than passed on: a turn refused for
    /// a stale setting would read as the agent failing.
    static func effort(environment: [String: String] = ProcessInfo.processInfo.environment,
                       defaults: UserDefaults = .standard) -> String? {
        chosen(environment[effortOverride] ?? defaults.string(forKey: effortKey)).flatMap {
            efforts.contains($0) ? $0 : nil
        }
    }

    private static func chosen(_ text: String?) -> String? {
        let word = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return word.isEmpty ? nil : word
    }

    /// Where the person's login shell finds `codex`; nil when it finds none.
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentProgram? {
        AgentPrograms.locate(name: "codex", override: override, usual: { home in
            ["\(home)/.local/bin/codex", "\(home)/.codex/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
                + AgentPrograms.nvm("codex", home: home)
        }, environment: environment)
    }

    /// The arguments of one turn: each event as a line of JSON, the project
    /// as the working root with the workspace writable beside it, and the
    /// sandbox in place of the approvals Codex's `exec` cannot ask for. A
    /// later turn of a conversation resumes its thread. The options come
    /// before `resume`, which takes none of them itself, and the prompt is a
    /// positional argument, so that the process never waits on its input.
    /// The model and the effort are given as Codex's own flag and config
    /// key, so that a turn from the panel is the turn a terminal would run.
    static func arguments(resume: String?, folder: URL, workspace: URL?, images: [String] = [],
                          model: String? = nil, effort: String? = nil, prompt: String) -> [String] {
        var arguments = ["exec", "--json", "--cd", folder.path]
        if let workspace, workspace.standardizedFileURL.path != folder.standardizedFileURL.path {
            arguments += ["--add-dir", workspace.path]
        }
        if let model, !model.isEmpty { arguments += ["-m", model] }
        if let effort, !effort.isEmpty { arguments += ["-c", "model_reasoning_effort=\(effort)"] }
        arguments += ["-s", "workspace-write", "--skip-git-repo-check"]
        if let resume { arguments += ["resume", resume] }
        let attachedImages = images.prefix(AgentAttachments.mostImages)
        for image in attachedImages { arguments += ["-i", image] }
        // The image flag takes multiple files. End its arguments before the prompt.
        if !attachedImages.isEmpty { arguments.append("--") }
        arguments.append(prompt)
        return arguments
    }
}

/// What one line of `codex exec --json` means to the panel. Pure, for the
/// tests: only four shapes matter, and the lines before a line are what it
/// is read with.
enum CodexEvents {
    /// What the lines before this one left: the words a commentary message
    /// gives the command that follows, the commands already said, so that
    /// one completed without a start still says itself, and whether the
    /// turn has ended.
    struct Reading {
        /// The agent's last description of what it is about to do.
        var commentary: String?
        /// The command items the panel has been told about.
        var started: Set<String> = []
        /// The turn said it was over, so the process ending is no news.
        var ended = false

        init() {}
    }

    /// The events one line of JSON makes, with what it leaves for the next.
    static func events(_ object: [String: Any], _ reading: inout Reading, folder: URL? = nil) -> [AgentEvent] {
        switch object["type"] as? String {
        case "thread.started":
            guard let id = object["thread_id"] as? String, !id.isEmpty else { return [] }
            return [.started(threadID: id)]
        case "turn.completed":
            reading.ended = true
            return [.ended(error: nil)]
        case "turn.failed", "error":
            reading.ended = true
            return [.ended(error: reason(object) ?? "Codex stopped without saying why")]
        case "item.started", "item.completed":
            guard let item = object["item"] as? [String: Any] else { return [] }
            let done = object["type"] as? String == "item.completed"
            switch item["type"] as? String {
            case "agent_message":
                // Words arrive whole: Codex has no token deltas, so a reply
                // appears when it is finished rather than growing.
                let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard done, !text.isEmpty else { return [] }
                // What it says while it works is the live line's words for
                // the command that follows, not a message of its own.
                if item["phase"] as? String == "commentary" {
                    reading.commentary = text
                    return []
                }
                return [.said(text: text, final: true)]
            case "command_execution":
                let use = item["id"] as? String ?? ""
                let command = shell(item["command"] as? String ?? "")
                var events: [AgentEvent] = []
                if reading.started.insert(use).inserted {
                    events.append(.activity(use: use, name: "Bash",
                                            summary: ClaudeTranscripts.shortened(command, folder: folder),
                                            step: step(command, said: reading.commentary)))
                    reading.commentary = nil
                }
                if done {
                    let status = item["status"] as? String ?? ""
                    let failed = (item["exit_code"] as? Int ?? 0) != 0 || status == "failed" || status == "refused"
                    events.append(.finished(use: use, output: item["aggregated_output"] as? String ?? "", ok: !failed))
                }
                return events
            default:
                return []
            }
        default:
            return []
        }
    }

    /// What a failure said, from the shapes Codex writes an error in.
    static func reason(_ object: [String: Any]) -> String? {
        for key in ["error", "message"] {
            if let text = object[key] as? String, !text.isEmpty { return text }
            if let inner = object[key] as? [String: Any], let text = inner["message"] as? String, !text.isEmpty { return text }
        }
        return nil
    }

    /// The command itself, without the shell Codex runs it through:
    /// "/bin/zsh -lc cat note.txt" is `cat note.txt`, quoted as one argument
    /// or not.
    static func shell(_ command: String) -> String {
        let pattern = #"^\s*\S*(?:ba|z|d)?sh\s+-[a-zA-Z]*c\s+"#
        guard let range = command.range(of: pattern, options: .regularExpression) else { return command }
        var rest = String(command[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        for quote in ["\"", "'"] where rest.hasPrefix(quote) && rest.hasSuffix(quote) && rest.count > 1 {
            rest = String(rest.dropFirst().dropLast())
        }
        return rest.isEmpty ? command : rest
    }

    /// The live line for a command: its kind is always read from the
    /// command, so the picture never depends on the model's words, and its
    /// words are what the agent said it was doing, or the command itself.
    static func step(_ command: String, said: String?) -> AgentActivity.Step {
        let read = AgentActivity.command(command)
        return AgentActivity.Step(kind: read.kind, label: said.flatMap(sentence).flatMap(AgentActivity.phrase) ?? read.label)
    }

    /// The first sentence of what the agent said, which the line has room for.
    static func sentence(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let first = line.components(separatedBy: ". ").first ?? line
        return first.isEmpty ? nil : first
    }
}

/// One conversation with Codex: a process a turn, started in the project's
/// folder, read as lines of JSON, and the thread it gave the first turn,
/// which later turns resume.
@MainActor
final class CodexBackend: AgentBackend {
    let thread: String
    let folder: URL

    private let setup: AgentStart
    private let onEvent: @MainActor (AgentEvent) -> Void
    /// Codex's own thread: what a conversation resumes by, from the first
    /// turn's `thread.started`. While it is nil the next message is a
    /// thread's first and carries the panel's instructions.
    private var threadID: String?
    private var process: AgentProcess?
    private var reading = CodexEvents.Reading()

    var isRunning: Bool { process?.isRunning ?? false }

    init(_ setup: AgentStart, onEvent: @escaping @MainActor (AgentEvent) -> Void) {
        self.setup = setup
        self.onEvent = onEvent
        thread = setup.thread
        folder = setup.folder
        threadID = setup.resume
        // Codex has no handshake and lists no skills, so the panel is told
        // at once that nothing more is coming.
        DispatchQueue.main.async { MainActor.assumeIsolated { onEvent(.ready(commands: nil)) } }
    }

    func send(_ message: AgentMessage) {
        // Codex has no `--append-system-prompt`: the panel's instructions
        // are the head of a thread's first message, before the app's
        // context, and are not repeated on later turns of the same thread.
        let text = threadID == nil ? setup.prompt + "\n\n" + message.text : message.text
        let images = message.attachments.compactMap { attachment in
            attachment.kind == .image ? attachment.path : nil
        }.filter { FileManager.default.fileExists(atPath: $0) }
        let arguments = CodexCLI.arguments(resume: threadID, folder: setup.folder, workspace: setup.workspace,
                                           images: images, model: setup.model, effort: setup.effort, prompt: text)
        reading = CodexEvents.Reading()
        do {
            process = try AgentProcess(
                executable: setup.program.executable, arguments: arguments, folder: setup.folder,
                environment: setup.environment, input: false,
                onEvent: { [weak self] event in self?.took(event) },
                onExit: { [weak self] status, said in self?.exited(status: status, said: said) }
            )
        } catch {
            process = nil
            onEvent(.failed(error.localizedDescription))
        }
    }

    /// Codex's `exec` asks the panel nothing: what Claude Code would have
    /// shown as a card the sandbox decides instead.
    func answer(_ request: String, _ response: [String: Any]) {}

    func stop() {
        process?.kill()
    }

    func end() {
        process?.kill()
        process = nil
    }

    private func took(_ object: [String: Any]) {
        for event in CodexEvents.events(object, &reading, folder: folder) {
            if case .started(let id) = event { threadID = id }
            onEvent(event)
        }
    }

    /// The turn's process ended. One that said its turn was over is no
    /// news; one that stopped first ends the turn with what it said.
    private func exited(status: Int32, said: String) {
        process = nil
        guard !reading.ended else { return }
        reading.ended = true
        let reason = said.trimmingCharacters(in: .whitespacesAndNewlines)
        onEvent(.ended(error: "Codex ended (status \(status))\(reason.isEmpty ? "." : ": \(reason.suffix(400))")"))
    }
}
