import AppKit
import Observation

/// Which agent answers in the panel: the person's own Claude Code, or their
/// own Codex. The panel talks to a backend, not to a program, so the two are
/// one seam apart: each is given a turn to run and answers with the events
/// below, and nothing else in the panel knows which is at work.
enum AgentKind: String, CaseIterable, Sendable {
    case claudeCode = "claude"
    case codex

    /// What the person's defaults call the agent they chose in Settings.
    static let key = "agent.backend"
    /// `AAW_AGENT_KIND`, "claude" or "codex", chooses the agent for a
    /// scripted run or a test, over the choice in Settings.
    static let override = "AAW_AGENT_KIND"

    /// The agent the panel drives: the environment's word, else the
    /// person's choice, else Codex, which this fork runs by default.
    static func chosen(environment: [String: String] = ProcessInfo.processInfo.environment,
                       defaults: UserDefaults = .standard) -> AgentKind {
        if let named = environment[override]?.lowercased(), let kind = AgentKind(rawValue: named) { return kind }
        return defaults.string(forKey: key).flatMap(AgentKind.init(rawValue:)) ?? .codex
    }

    /// The agent's name, as the panel says it to the person.
    var name: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }

    /// How the person signs in, in the words the panel's lines are built
    /// from: "sign in by running `claude` in a terminal".
    var signIn: String {
        switch self {
        case .claudeCode: "sign in by running `claude` in a terminal"
        case .codex: "sign in by running `codex login` in a terminal"
        }
    }

    /// The way back from being signed out: "run `claude` in a terminal and
    /// sign in".
    var signInAgain: String {
        switch self {
        case .claudeCode: "run `claude` in a terminal and sign in"
        case .codex: "run `codex login` in a terminal and sign in"
        }
    }

    /// Whether the agent keeps a record of its conversations that the panel
    /// reads: Claude Code's transcripts, which a thread's earlier messages
    /// and a session started in a terminal are drawn from. Codex keeps its
    /// own rollouts, which the panel does not read.
    var hasTranscripts: Bool { self == .claudeCode }

    /// The agent's own name for a conversation the panel knows, which the
    /// next turn continues: Claude Code's is the ID the panel gave it, once
    /// it has had a turn; Codex's is the thread it answered the first turn
    /// with, kept beside the conversation. Nil begins one.
    func resume(_ entry: ThreadList.Entry?, started: Bool) -> String? {
        switch self {
        case .claudeCode: started ? entry?.id : nil
        case .codex: entry?.agent
        }
    }
}

/// The agent chosen in Settings › Agent, kept in the app's defaults across
/// launches. Changing it takes effect for the next conversation a window
/// starts; a turn under way is left alone.
@MainActor
@Observable
public final class AgentChoice {
    public static let shared = AgentChoice(defaults: .standard)

    @ObservationIgnored private let defaults: UserDefaults

    /// The agent, as `AgentKind` names it.
    var kind: AgentKind {
        didSet { if kind != oldValue { defaults.set(kind.rawValue, forKey: AgentKind.key) } }
    }

    /// The model Codex runs, and how hard it thinks. Empty is Codex's own
    /// choice in `~/.codex/config.toml`, which the panel then says nothing
    /// about rather than guessing a name for.
    var codexModel: String {
        didSet { if codexModel != oldValue { defaults.set(codexModel, forKey: CodexCLI.modelKey) } }
    }

    var codexEffort: String {
        didSet { if codexEffort != oldValue { defaults.set(codexEffort, forKey: CodexCLI.effortKey) } }
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        kind = AgentKind.chosen(environment: [:], defaults: defaults)
        codexModel = CodexCLI.model(environment: [:], defaults: defaults) ?? ""
        codexEffort = CodexCLI.effort(environment: [:], defaults: defaults) ?? ""
    }
}

/// What the panel hears from whichever agent it drives. Both backends speak
/// these and nothing else, so the panel reads one stream of events rather
/// than one agent's JSON.
enum AgentEvent {
    /// The agent's own thread for this conversation, which later turns
    /// resume; kept beside the conversation in `.daw/threads.json`.
    case started(threadID: String)
    /// The agent answered the panel's handshake, with the skills it runs by
    /// name where it lists any; nil when it listed none.
    case ready(commands: [AgentCommand]?)
    /// The agent's words: a piece of a message as it is typed, with `final`
    /// false, which the panel adds to the words already shown; or a whole
    /// message, with `final` true, which closes them.
    case said(text: String, final: Bool)
    /// A command or tool the agent runs: its own ID, its name, what it was
    /// given in a line, and the step the live line says while it runs.
    case activity(use: String, name: String, summary: String, step: AgentActivity.Step)
    /// What that command or tool returned, and whether it went well.
    case finished(use: String, output: String, ok: Bool)
    /// Something the agent asks the person, which only an agent that asks
    /// sends: the request's ID, the tool and what it was given.
    case asks(request: String, tool: String, input: [String: Any])
    /// A word from the backend for the conversation.
    case note(String)
    /// The turn ended; `error` is what went wrong when something did.
    case ended(error: String?)
    /// The agent itself could not be run.
    case failed(String)
    /// The agent's process ended, with its status and what it said on
    /// stderr; sent by a backend that holds one between turns.
    case exited(status: Int32, said: String)
}

/// The program the panel runs as its agent, and the PATH the person's shell
/// has, which the agent's own commands need to find `uv`, `node` and the rest.
struct AgentProgram: Equatable {
    var executable: URL
    var path: String
}

/// What a conversation is started with, whichever agent runs it.
struct AgentStart {
    /// The conversation's ID, which the panel chose and keeps.
    var thread: String
    /// The agent's own thread to continue; nil begins one.
    var resume: String?
    /// The project's folder, where the agent works.
    var folder: URL
    /// The workspace, attached to the conversation when there is one.
    var workspace: URL?
    /// The panel's own instructions for the agent.
    var prompt: String
    var program: AgentProgram
    /// The environment the agent inherits, `daw` ahead on its PATH.
    var environment: [String: String]
    /// The model the agent runs and how hard it thinks, as Settings › Agent
    /// sets them; nil leaves the agent its own choice. Codex takes both as
    /// flags of a turn; Claude Code is given neither and runs the model its
    /// own settings name.
    var model: String? = nil
    var effort: String? = nil
}

/// A message as the panel sends it: the person's words with the app's
/// context ahead of them, and what they attached, which each backend gives
/// its agent in its own way.
struct AgentMessage {
    var text: String
    var attachments: [AgentAttachment] = []
}

/// One agent behind the panel. A backend is made for a conversation, is
/// given its turns and stopped, and says what happens as `AgentEvent`s on
/// the main thread.
@MainActor
protocol AgentBackend: AnyObject {
    /// The conversation and the folder the backend is on.
    var thread: String { get }
    var folder: URL { get }
    /// Whether the agent is at work for it now.
    var isRunning: Bool { get }
    /// Starts a turn with the person's message.
    func send(_ message: AgentMessage)
    /// Answers a request the agent made, for an agent that asks any.
    func answer(_ request: String, _ response: [String: Any])
    /// Interrupts the turn; the conversation stays resumable.
    func stop()
    /// Ends the conversation.
    func end()
}

/// Making the backend the person chose, and finding the program it runs.
enum AgentBackends {
    /// Where the person's login shell finds the agent; nil when it finds none.
    nonisolated static func locate(_ kind: AgentKind, environment: [String: String]) -> AgentProgram? {
        switch kind {
        case .claudeCode: ClaudeCode.locate(environment: environment)
        case .codex: CodexCLI.locate(environment: environment)
        }
    }

    /// The backend for a conversation, started; it throws only where the
    /// agent holds a process between turns and that process would not start.
    @MainActor
    static func start(_ kind: AgentKind, _ start: AgentStart,
                      onEvent: @escaping @MainActor (AgentEvent) -> Void) throws -> any AgentBackend {
        switch kind {
        case .claudeCode: try ClaudeBackend(start, onEvent: onEvent)
        case .codex: CodexBackend(start, onEvent: onEvent)
        }
    }
}

/// Finding a program as the person's shell finds it. An app opened from the
/// Finder has a bare PATH, and an agent is usually installed by a version
/// manager or an installer the shell sets up, so the shell is asked for its
/// own PATH along with the program.
enum AgentPrograms {
    /// Where the person's login shell finds `name`, asked once; nil when it
    /// finds none. `override`, when the environment names it, is a program
    /// run in its place, for a scripted run or a test.
    static func locate(name: String, override: String, usual: (String) -> [String],
                       environment: [String: String]) -> AgentProgram? {
        if let named = environment[override], !named.isEmpty {
            return AgentProgram(executable: URL(fileURLWithPath: named), path: environment["PATH"] ?? "/usr/bin:/bin")
        }
        let shell = environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        // An interactive login shell: a version manager such as nvm, which
        // installs these agents, is usually set up in the interactive file.
        if let found = ask(shell, "-lic", name: name) { return found }
        // Without its word, which a slow interactive file can take past the
        // limit: every copy the other routes find, and the newest of them.
        // A login shell without that file, or a usual place, can hold a copy
        // left from an earlier install, too old for the arguments a
        // conversation is started with, as /usr/local/bin did on this Mac.
        var found = [ask(shell, "-lc", name: name)].compactMap { $0 }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for candidate in usual(home) where FileManager.default.isExecutableFile(atPath: candidate) {
            let path = (environment["PATH"] ?? "") + ":" + (candidate as NSString).deletingLastPathComponent
            found.append(AgentProgram(executable: URL(fileURLWithPath: candidate), path: path))
        }
        return newest(found) { located in
            run(located.executable.path, ["--version"], path: located.path).flatMap(version)
        }
    }

    /// Every copy of `name` a version manager put under `~/.nvm`, newest
    /// version of node first.
    static func nvm(_ name: String, home: String) -> [String] {
        let nvm = "\(home)/.nvm/versions/node"
        return ((try? FileManager.default.contentsOfDirectory(atPath: nvm))?.sorted().reversed() ?? [])
            .map { "\(nvm)/\($0)/bin/\(name)" }
    }

    /// Where a login shell started with `flags` finds the program, and its PATH.
    private static func ask(_ shell: String, _ flags: String, name: String) -> AgentProgram? {
        guard let answer = run(shell, [flags, "printf '%s\\n' \"$(command -v \(name))\" \"$PATH\""]) else { return nil }
        let lines = answer.split(separator: "\n").map(String.init)
        guard lines.count >= 2, let program = lines.first(where: { $0.hasPrefix("/") && $0.hasSuffix(name) }),
              let path = lines.last(where: { $0.contains(":") }) else { return nil }
        return AgentProgram(executable: URL(fileURLWithPath: program), path: path)
    }

    /// The copy whose version is highest, the first of equals; one that
    /// gives no version counts below any that does. A copy found twice, as
    /// through a link, is asked once.
    static func newest(_ found: [AgentProgram], version: (AgentProgram) -> [Int]?) -> AgentProgram? {
        var seen = Set<String>()
        var best: (located: AgentProgram, version: [Int])?
        for located in found where seen.insert(located.executable.resolvingSymlinksInPath().path).inserted {
            let number = version(located) ?? []
            if best.map({ $0.version.lexicographicallyPrecedes(number) }) ?? true { best = (located, number) }
        }
        return best?.located
    }

    /// The version in what a program printed, "2.1.312 (Claude Code)" as
    /// [2, 1, 312] and "codex-cli 0.177.3" as [0, 177, 3], or nil: the first
    /// word that is numbers with dots between them.
    static func version(_ text: String) -> [Int]? {
        for word in text.split(whereSeparator: \.isWhitespace) {
            let parts = word.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            guard !parts.isEmpty, !parts.contains(nil) else { continue }
            return parts.compactMap { $0 }
        }
        return nil
    }

    /// What a program printed, or nil when it could not run, failed, or
    /// took longer than `limit` seconds. It is given no input: an
    /// interactive shell with the app's input would wait on it. `path`, when
    /// given, is its PATH, where a copy run by node finds it.
    static func run(_ program: String, _ arguments: [String], path: String? = nil, limit: Double = 15) -> String? {
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        if let path {
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = path
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        // Read as it comes: a shell that prints more than a pipe holds
        // would otherwise wait for a reader.
        var data = Data()
        let reading = DispatchQueue(label: "aaw.agent.locate")
        let read = DispatchGroup()
        read.enter()
        reading.async {
            data = out.fileHandleForReading.readDataToEndOfFile()
            read.leave()
        }
        if done.wait(timeout: .now() + limit) == .timedOut {
            // Killed, not terminated: an interactive shell ignores SIGTERM
            // and would stay behind, as a few did on this Mac.
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        read.wait()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// What the panel tells the agent beyond what a terminal session has, for
/// whichever agent answers: where it is, that `daw` is the app's own, what
/// is allowed without asking, what each message carries, and that the person
/// reads a panel, not a terminal. Claude Code is given it with
/// `--append-system-prompt`; Codex, which has no such flag, is given it at
/// the head of a thread's first message.
enum AgentPrompt {
    /// A project outside the workspace is given the workspace's
    /// instructions here, which a session started in it has by location.
    static func text(project: URL, dawOnPath: Bool, workspace: URL?, workspaceText: String?,
                     kind: AgentKind = .claudeCode) -> String {
        let daw = dawOnPath
            ? "`daw` is on your PATH and is the app's own copy; `uv run daw` is the same engine in this checkout."
            : "Use `uv run daw`, which runs from a project's folder."
        let allowed: String = switch kind {
        case .claudeCode:
            "You run in Claude Code's auto mode, so most actions run without asking, and your `daw` commands on this project always do; what auto mode would still ask about is shown to the person to allow or refuse, so prefer `daw` and ask in words before reaching outside the project."
        case .codex:
            "You run in Codex's workspace-write sandbox with this project as your working directory, so your commands here run without asking and nothing is shown to the person to allow or refuse; a command that reaches outside is refused by the sandbox, so prefer `daw`, and where you would need something outside the project, say so in words instead."
        }
        let describing: String = switch kind {
        case .claudeCode:
            "The person sees your words, never your commands: while a command runs, the panel shows its description as one short line, so write each description as a musician would say it, a few words in \"-ing\" that name the song's own parts, such as \"Setting the 808's level\" or \"Rendering the drop\", never a path, flag, file or tool name."
        case .codex:
            "The person sees your words, never your commands: before each command say in one short line what you are about to do, as a musician would, a few words in \"-ing\" that name the song's own parts, such as \"Setting the 808's level\" or \"Rendering the drop\", never a path, flag, file or tool name; the panel shows that line while the command runs."
        }
        var text = "You are the agent in the AAW app's panel, working on the project at \(project.path), which is open in the window beside the panel. Its folder is your working directory, so PROJECT is `.` in every `daw` command. \(daw) \(allowed) Each message from the person begins with a block from the app, between <app-context> tags: what is selected, the start position and loop, whether the song plays, and what the person changed in the window since your last turn; read their edits as direction and do not undo them. A message that runs a skill, `/name` and its words, has the block after the words instead, and the block is not part of the skill's arguments. What the person attached to a message is listed between <attachments> tags, a line each with its kind, its path or reference and what the app knows of it; an image among them is in the message for you to see. A name after `@` in their words, such as @drums, is something in the song or the project and has its own line there with the reference `daw` takes for it: a track as tracks.T, a group as groups.G, a return as returns.R, a clip as @N, a sample as samples.ID, a section as sections.ID, a marker as markers.ID, a reference in the library by its name for `daw reference show` and `daw compare --reference`, a file by its path; read it with `daw get` and address it by that reference, and where two lines share a name the words meant one of them, so ask or say which you took. Reading an attached file needs no approval: read a sound with `daw samples inspect`, `daw samples analyze` and `daw samples beats`, measure a mix with `daw listen`, and import it with `daw samples import` before you place it; read and place a MIDI file with `daw midi import`; read a document with Read; a video is a path and nothing you have reads it, so say so; a clip is read by its reference with `daw get` and `daw clip`. A sound the person recorded in the panel, hummed, beatboxed or played, has `recorded at` in its line with the song's tempo and, when the song was playing, the bar and the beat its first frame was heard against: read its hits with `daw samples beats` and its pitch with `daw samples analyze`, write what you read as notes or hits, and where the line gives a beat place them from it, since that is where the person heard the song; with the song stopped, start them on a bar. Say what you read and that you did not hear it. Work a part at a time, so the person watches the song grow. \(describing) Keep replies short and say what you changed."
        if let workspace {
            text += "\n\nThe workspace, with the person's instructions, taste and skills for all their music, is \(workspace.path)."
        }
        if let workspaceText, !workspaceText.isEmpty {
            text += "\n\nThis project is outside the workspace, so the workspace's instructions follow here.\n\n" + workspaceText
        }
        return text
    }
}
