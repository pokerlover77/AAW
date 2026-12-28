import AAWCore
import XCTest
@testable import AAWApp

/// The Codex backend: what one line of `codex exec --json` means to the
/// panel, what a turn is started with, and the whole path over a program
/// standing in for Codex that prints the lines a real session printed.
@MainActor
final class AgentCodexTests: XCTestCase {
    private var scratch: URL!
    private var log: URL!

    private nonisolated static let folders: URL = {
        let root = URL(fileURLWithPath: "/tmp/aaw-codex-\(UUID().uuidString.prefix(8))")
        setenv("AAW_HOST_DIR", root.appendingPathComponent("hosts").path, 1)
        setenv("AAW_DATA_DIR", root.appendingPathComponent("data").path, 1)
        setenv("AAW_WORKSPACE", root.appendingPathComponent("workspace").path, 1)
        return root
    }()

    // MARK: What a line means

    /// The lines of the session captured from Codex 0.177.3 on this Mac on
    /// December 15, 2026: a thread, a turn, one answer and the usage.
    nonisolated static let pong = """
    {"type":"thread.started","thread_id":"01a27b72-99a0-7e01-a17b-c111da243f92"}
    {"type":"turn.started"}
    {"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"PONG.","phase":"final_answer"}}
    {"type":"turn.completed","usage":{"input_tokens":19065,"cached_input_tokens":5760,"output_tokens":7,"reasoning_output_tokens":0}}
    """

    /// The same with a shell command in the turn, as Codex printed it.
    nonisolated static let withCommand = """
    {"type":"thread.started","thread_id":"01a27b72-99a0-7e01-a17b-c111da243f92"}
    {"type":"turn.started"}
    {"type":"item.completed","item":{"id":"item_0","type":"agent_message","phase":"commentary","text":"Reading your note. Then I will say what it holds."}}
    {"type":"item.started","item":{"id":"item_1","type":"command_execution","command":"/bin/zsh -lc cat note.txt","aggregated_output":"","exit_code":null,"status":"in_progress"}}
    {"type":"item.completed","item":{"id":"item_1","type":"command_execution","command":"/bin/zsh -lc cat note.txt","aggregated_output":"hi\\n","exit_code":0,"status":"completed"}}
    {"type":"turn.completed","usage":{"input_tokens":19065,"cached_input_tokens":5760,"output_tokens":7,"reasoning_output_tokens":0}}
    """

    /// The events a session's lines make, in order, read as the backend
    /// reads them: each line with what the lines before it left.
    private func events(_ session: String, folder: URL? = nil) -> [String] {
        var reading = CodexEvents.Reading()
        return session.split(separator: "\n").flatMap { line -> [AgentEvent] in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                XCTFail("not a line of JSON: \(line)")
                return []
            }
            return CodexEvents.events(object, &reading, folder: folder)
        }.map(\.description)
    }

    func testACapturedSessionIsReadAsTheThreadTheWordsAndTheEnd() {
        XCTAssertEqual(events(Self.pong), [
            "started 01a27b72-99a0-7e01-a17b-c111da243f92",
            "said PONG.",
            "ended",
        ], "the thread is kept, the answer is one whole message, and the turn ends with no error")
    }

    func testACommandSaysItselfAndWhatItReturned() {
        XCTAssertEqual(events(Self.withCommand), [
            "started 01a27b72-99a0-7e01-a17b-c111da243f92",
            "runs item_1 Bash cat note.txt · files Reading your note",
            "done item_1 → hi",
            "ended",
        ], "the commentary is the live line's words, not a message; the shell Codex runs the command through is off the line")
    }

    func testTheCommandItselfSaysTheLineWithNoCommentary() {
        let line = """
        {"type":"item.started","item":{"id":"item_7","type":"command_execution","command":"/bin/zsh -lc 'daw render . --out mix.wav'","aggregated_output":"","exit_code":null,"status":"in_progress"}}
        """
        XCTAssertEqual(events(line), ["runs item_7 Bash daw render . --out mix.wav · rendering Rendering"],
                       "with nothing said, the panel shows the command and reads its kind from it")
    }

    /// A command that ran and failed, such as a `daw` command on a
    /// reference that is not there. A command the sandbox refuses before it
    /// runs is not this: Codex 0.177.3 sends no `command_execution` item at
    /// all for one, and only the agent's own words say what happened.
    func testACommandThatFailedSaysSoWithWhatItPrinted() {
        let session = """
        {"type":"item.started","item":{"id":"item_2","type":"command_execution","command":"/bin/zsh -lc touch /etc/x","aggregated_output":"","exit_code":null,"status":"in_progress"}}
        {"type":"item.completed","item":{"id":"item_2","type":"command_execution","command":"/bin/zsh -lc touch /etc/x","aggregated_output":"touch: /etc/x: Read-only file system","exit_code":1,"status":"failed"}}
        """
        XCTAssertEqual(events(session), [
            "runs item_2 Bash touch /etc/x · files Tidying files",
            "failed item_2 → touch: /etc/x: Read-only file system",
        ], "a command that failed keeps its line, with what it printed, and nothing is asked of the person")
    }

    func testACommandCompletedWithoutItsStartStillSaysItself() {
        let line = """
        {"type":"item.completed","item":{"id":"item_3","type":"command_execution","command":"daw status .","aggregated_output":"ok","exit_code":0,"status":"completed"}}
        """
        XCTAssertEqual(events(line), ["runs item_3 Bash daw status . · reading Reading the song", "done item_3 → ok"],
                       "a line the panel never saw started is both said and finished")
    }

    func testATurnThatFailedEndsWithWhatItSaid() {
        let session = """
        {"type":"turn.failed","error":{"message":"stream error: 401 Unauthorized; run codex login"}}
        """
        XCTAssertEqual(events(session), ["ended ✗ stream error: 401 Unauthorized; run codex login"])
        XCTAssertTrue(AgentPanel.isSignedOut("stream error: 401 Unauthorized; run codex login"),
                      "a turn that failed for a login is shown as signed out")
    }

    func testLinesThePanelHasNoUseForAreSkipped() {
        let session = """
        {"type":"turn.started"}
        {"type":"item.started","item":{"id":"item_0","type":"reasoning"}}
        {"type":"item.completed","item":{"id":"item_0","type":"agent_message","phase":"commentary","text":""}}
        {"type":"thread.started","thread_id":""}
        """
        XCTAssertEqual(events(session), [], "the turn starting, reasoning, an empty word and a thread with no ID say nothing")
    }

    func testTheShellWrapperIsTakenOffTheCommand() {
        XCTAssertEqual(CodexEvents.shell("/bin/zsh -lc cat note.txt"), "cat note.txt")
        XCTAssertEqual(CodexEvents.shell("bash -c 'daw status .'"), "daw status .")
        XCTAssertEqual(CodexEvents.shell("daw status ."), "daw status .", "a command with no shell around it is left alone")
        XCTAssertEqual(CodexEvents.shell(""), "")
    }

    func testTheFirstSentenceIsWhatTheLineSays() {
        XCTAssertEqual(CodexEvents.sentence("Setting the 808's level. Then rendering."), "Setting the 808's level")
        XCTAssertEqual(CodexEvents.sentence("Render the drop\nand measure it"), "Render the drop")
        XCTAssertNil(CodexEvents.sentence(""))
        XCTAssertEqual(CodexEvents.step("daw render .", said: "Render the drop"),
                       AgentActivity.Step(kind: .rendering, label: "Rendering the drop"),
                       "the words are the agent's, turned to \"-ing\"; the kind is always read from the command")
    }

    // MARK: What a turn is started with

    func testTheArguments() {
        let project = URL(fileURLWithPath: "/p/Song")
        XCTAssertEqual(CodexCLI.arguments(resume: nil, folder: project, workspace: URL(fileURLWithPath: "/w"), prompt: "P"), [
            "exec", "--json", "--cd", "/p/Song", "--add-dir", "/w",
            "-s", "workspace-write", "--skip-git-repo-check", "P",
        ])
        XCTAssertEqual(CodexCLI.arguments(resume: "01a27b72", folder: project, workspace: nil, prompt: "P"), [
            "exec", "--json", "--cd", "/p/Song", "-s", "workspace-write", "--skip-git-repo-check", "resume", "01a27b72", "P",
        ], "the options come before `resume`, which takes none of them itself, and the thread before the words")
        XCTAssertEqual(CodexCLI.arguments(resume: nil, folder: project, workspace: project, prompt: "P"),
                       ["exec", "--json", "--cd", "/p/Song", "-s", "workspace-write", "--skip-git-repo-check", "P"],
                       "a workspace that is the project itself is not added twice")
        XCTAssertEqual(Array(CodexCLI.arguments(resume: "t", folder: project, workspace: nil, images: ["/i/one.png"], prompt: "P").suffix(6)),
                       ["resume", "t", "-i", "/i/one.png", "--", "P"],
                       "an image goes with the words it came with, after `resume`, whose own `-i` takes it")
        XCTAssertEqual(Array(CodexCLI.arguments(resume: nil, folder: project, workspace: nil, images: ["/i/one.png"], prompt: "P").suffix(4)),
                       ["-i", "/i/one.png", "--", "P"])
    }

    func testTheModelAndTheEffortAreGivenAsCodexsOwnFlagAndKey() {
        let project = URL(fileURLWithPath: "/p/Song")
        XCTAssertEqual(CodexCLI.arguments(resume: nil, folder: project, workspace: nil,
                                          model: "gpt-6.3-astra", effort: "medium", prompt: "P"),
                       ["exec", "--json", "--cd", "/p/Song", "-m", "gpt-6.3-astra",
                        "-c", "model_reasoning_effort=medium",
                        "-s", "workspace-write", "--skip-git-repo-check", "P"],
                       "both come before `resume`, which takes no options of its own")
        XCTAssertEqual(CodexCLI.arguments(resume: "t", folder: project, workspace: nil,
                                          model: "gpt-6.3-astra", effort: nil, prompt: "P"),
                       ["exec", "--json", "--cd", "/p/Song", "-m", "gpt-6.3-astra",
                        "-s", "workspace-write", "--skip-git-repo-check", "resume", "t", "P"],
                       "an effort left to Codex is not passed at all")
        XCTAssertEqual(CodexCLI.arguments(resume: nil, folder: project, workspace: nil,
                                          model: "", effort: "", prompt: "P"),
                       ["exec", "--json", "--cd", "/p/Song", "-s", "workspace-write", "--skip-git-repo-check", "P"],
                       "neither chosen is Codex's own config, and the turn says nothing about them")
    }

    func testTheModelAndTheEffortAreChosenInSettingsAndKept() {
        let defaults = UserDefaults(suiteName: "aaw.codex.model.\(UUID().uuidString)")!
        XCTAssertNil(CodexCLI.model(environment: [:], defaults: defaults))
        XCTAssertNil(CodexCLI.effort(environment: [:], defaults: defaults))
        let choice = AgentChoice(defaults: defaults)
        choice.codexModel = "gpt-6.3-astra"
        choice.codexEffort = "medium"
        XCTAssertEqual(CodexCLI.model(environment: [:], defaults: defaults), "gpt-6.3-astra")
        XCTAssertEqual(CodexCLI.effort(environment: [:], defaults: defaults), "medium")
        XCTAssertEqual(CodexCLI.model(environment: [CodexCLI.modelOverride: "gpt-6.2-sol"], defaults: defaults), "gpt-6.2-sol",
                       "the environment's word comes before the choice in Settings")
        choice.codexModel = "  "
        XCTAssertNil(CodexCLI.model(environment: [:], defaults: defaults), "a blank name is no choice at all")
        defaults.set("thorough", forKey: CodexCLI.effortKey)
        XCTAssertNil(CodexCLI.effort(environment: [:], defaults: defaults),
                     "a word Codex does not take is left out rather than refused mid-turn")
    }

    func testThePromptSaysWhatIsAllowedWithoutAsking() {
        let project = URL(fileURLWithPath: "/p/Song")
        let text = AgentPrompt.text(project: project, dawOnPath: true, workspace: nil, workspaceText: nil, kind: .codex)
        XCTAssertTrue(text.contains("/p/Song"))
        XCTAssertTrue(text.contains("workspace-write sandbox"), text.prefix(400).description)
        XCTAssertFalse(text.contains("auto mode"), "Codex has no auto mode and shows the person no cards")
        XCTAssertTrue(text.contains("before each command say in one short line what you are about to do"))
        XCTAssertEqual(AgentPrompt.text(project: project, dawOnPath: true, workspace: nil, workspaceText: nil, kind: .claudeCode),
                       ClaudeCode.prompt(project: project, dawOnPath: true, workspace: nil, workspaceText: nil),
                       "Claude Code is told what it was always told")
    }

    func testTheAgentIsChosenInSettingsAndCodexIsThisForksDefault() {
        let defaults = UserDefaults(suiteName: "aaw.codex.\(UUID().uuidString)")!
        XCTAssertEqual(AgentKind.chosen(environment: [:], defaults: defaults), .codex)
        defaults.set("claude", forKey: AgentKind.key)
        XCTAssertEqual(AgentKind.chosen(environment: [:], defaults: defaults), .claudeCode)
        XCTAssertEqual(AgentKind.chosen(environment: [AgentKind.override: "codex"], defaults: defaults), .codex,
                       "the environment's word comes before the choice in Settings")
        let choice = AgentChoice(defaults: defaults)
        XCTAssertEqual(choice.kind, .claudeCode)
        choice.kind = .codex
        XCTAssertEqual(defaults.string(forKey: AgentKind.key), "codex", "the choice is kept across launches")
    }

    func testCodexIsLocatedByTheOverride() {
        XCTAssertEqual(CodexCLI.locate(environment: [CodexCLI.override: "/x/codex", "PATH": "/a:/b"]),
                       AgentProgram(executable: URL(fileURLWithPath: "/x/codex"), path: "/a:/b"))
        XCTAssertEqual(AgentPrograms.version("codex-cli 0.177.3\n"), [0, 177, 3])
        XCTAssertEqual(AgentPrograms.version("2.1.312 (Claude Code)"), [2, 1, 312])
    }

    // MARK: The whole path over a stand-in

    /// A program that prints what Codex prints: the thread, a commentary
    /// line, a `daw` command with what it returned and the answer, and the
    /// turn's end. "short" is answered with words alone. It writes its
    /// arguments and its folder to a log, and an unrelated warning to
    /// stderr, which the panel must not read as events.
    nonisolated static let fake = """
    #!/usr/bin/env python3
    import json, os, sys
    argv = sys.argv[1:]
    log = open(os.environ["AAW_CODEX_LOG"], "a")
    log.write(json.dumps({"argv": argv, "cwd": os.getcwd()}) + "\\n")
    log.flush()
    def out(o):
        sys.stdout.write(json.dumps(o) + "\\n")
        sys.stdout.flush()
    sys.stderr.write("WARN mcp server `notes` failed to start\\n")
    prompt = argv[-1] if argv else ""
    thread = argv[argv.index("resume") + 1] if "resume" in argv else "01a27b72-99a0-7e01-a17b-c111da243f92"
    out({"type": "thread.started", "thread_id": thread})
    out({"type": "turn.started"})
    if prompt.rstrip().endswith("short"):
        out({"type": "item.completed", "item": {"id": "item_0", "type": "agent_message", "text": "PONG.", "phase": "final_answer"}})
    else:
        out({"type": "item.completed", "item": {"id": "item_0", "type": "agent_message", "phase": "commentary", "text": "Reading the song."}})
        out({"type": "item.started", "item": {"id": "item_1", "type": "command_execution", "command": "/bin/zsh -lc daw status .", "aggregated_output": "", "exit_code": None, "status": "in_progress"}})
        out({"type": "item.completed", "item": {"id": "item_1", "type": "command_execution", "command": "/bin/zsh -lc daw status .", "aggregated_output": "host: true\\n", "exit_code": 0, "status": "completed"}})
        out({"type": "item.started", "item": {"id": "item_2", "type": "command_execution", "command": "/bin/zsh -lc 'daw render . --out /nope/mix.wav'", "aggregated_output": "", "exit_code": None, "status": "in_progress"}})
        out({"type": "item.completed", "item": {"id": "item_2", "type": "command_execution", "command": "/bin/zsh -lc 'daw render . --out /nope/mix.wav'", "aggregated_output": "error: /nope is not a folder", "exit_code": 1, "status": "failed"}})
        out({"type": "item.completed", "item": {"id": "item_3", "type": "agent_message", "text": "All done; the render had nowhere to go.", "phase": "final_answer"}})
    out({"type": "turn.completed", "usage": {"input_tokens": 19065, "output_tokens": 7}})
    """

    override func setUp() async throws {
        _ = Self.folders
        scratch = SongModel.normal(FileManager.default.temporaryDirectory.appendingPathComponent("aaw codex \(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let program = scratch.appendingPathComponent("fake-codex")
        try Self.fake.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        log = scratch.appendingPathComponent("fake.log")
        setenv(AgentKind.override, AgentKind.codex.rawValue, 1)
        setenv(CodexCLI.override, program.path, 1)
        setenv("AAW_CODEX_LOG", log.path, 1)
    }

    override func tearDown() async throws {
        unsetenv(AgentKind.override)
        unsetenv(CodexCLI.override)
        unsetenv("AAW_CODEX_LOG")
        try FileManager.default.removeItem(at: scratch)
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: folders)
    }

    /// A workspace in the scratch folder, with a project under it.
    private func workspaceAndProject() throws -> URL {
        try "Use daw.\n".write(to: scratch.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let song = scratch.appendingPathComponent("projects/My Song/song.yaml")
        try FileManager.default.createDirectory(at: song.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "session: {length_beats: 16}\n".write(to: song, atomically: true, encoding: .utf8)
        return song
    }

    /// Spins the main run loop until the condition holds, or fails.
    private func wait(_ what: String, timeout: Double = 15, until done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !done() {
            if Date() > end { return XCTFail("Waited \(timeout) s for \(what)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Each turn the stand-in was started for: its arguments.
    private func starts() throws -> [[String]] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["argv"] as? [String]
        }
    }

    func testAudioGenerationRequestsReachNewAndResumedCodexTurns() throws {
        let song = try workspaceAndProject()
        let model = try SongModel(url: song)
        defer { model.close() }
        let agent = model.agent

        agent.send("Generate audio")
        wait("the first Codex turn") { !agent.working }
        agent.send("A low wind rising over four seconds")
        wait("the resumed Codex turn") { !agent.working }

        let turns = try starts()
        XCTAssertEqual(turns.count, 2)
        XCTAssertTrue(turns.last?.contains("resume") == true)
        let prompts = turns.compactMap(\.last)
        XCTAssertEqual(prompts.map { $0.components(separatedBy: "</app-context>").last?.trimmingCharacters(in: .whitespacesAndNewlines) },
                       ["Generate audio", "A low wind rising over four seconds"])
        XCTAssertTrue(prompts.allSatisfy { $0.contains("audiogen:generate-audio") })
        XCTAssertTrue(prompts.allSatisfy { $0.contains("a new audio track at beat 0.0") })
    }

    func testATurnRunsACommandAndAnswersWithNoCards() throws {
        let song = try workspaceAndProject()
        let model = try SongModel(url: song)
        defer { model.close() }
        let agent = model.agent
        XCTAssertEqual(agent.kind, .codex)

        agent.draft = "hello"
        agent.send()
        XCTAssertTrue(agent.working)
        wait("the turn") { !agent.working }
        XCTAssertEqual(agent.entries.map(\.description), [
            "you: hello",
            "tool Bash daw status . → host: true\n",
            "tool Bash daw render . --out /nope/mix.wav ✗ error: /nope is not a folder",
            "agent: All done; the render had nowhere to go.",
        ], "the words arrive whole, the commands are no rows of their own, and nothing was asked of the person")
        XCTAssertFalse(agent.entries.contains { if case .approval = $0 { true } else { false } },
                       "under Codex nothing is shown to the person to allow or refuse")
        XCTAssertNil(agent.activity)
        XCTAssertNil(agent.streamingID, "Codex has no token deltas, so nothing streams")

        // The stand-in was started in the project's folder, with the
        // workspace writable beside it and the sandbox in place of cards,
        // and given the panel's instructions and the app's context with
        // the person's words.
        let started = try XCTUnwrap(try starts().first)
        XCTAssertEqual(started.prefix(4), ["exec", "--json", "--cd", song.deletingLastPathComponent().path])
        XCTAssertEqual(started.firstIndex(of: "--add-dir").map { started[$0 + 1] }, scratch.path)
        XCTAssertEqual(started.firstIndex(of: "-s").map { started[$0 + 1] }, "workspace-write")
        XCTAssertTrue(started.contains("--skip-git-repo-check"))
        XCTAssertFalse(started.contains("resume"))
        let prompt = try XCTUnwrap(started.last)
        XCTAssertTrue(prompt.hasPrefix("You are the agent in the AAW app's panel"), String(prompt.prefix(80)))
        XCTAssertTrue(prompt.contains("<app-context>"))
        XCTAssertTrue(prompt.hasSuffix("hello"))
    }

    /// A stand-in that takes SIGTERM and goes on working, as a turn that
    /// outlived the app that sent it did.
    private nonisolated static let deaf = """
    #!/usr/bin/env python3
    import json, os, signal, sys, time
    signal.signal(signal.SIGTERM, lambda *a: None)
    open(os.environ["AAW_DEAF_PID"], "w").write(str(os.getpid()))
    sys.stdout.write(json.dumps({"type": "thread.started", "thread_id": "01a27b72"}) + "\\n")
    sys.stdout.flush()
    time.sleep(600)
    """

    func testAStoppedTurnIsEndedEvenWhenItIgnoresBeingAskedTo() throws {
        let program = scratch.appendingPathComponent("deaf-codex")
        try Self.deaf.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let pidFile = scratch.appendingPathComponent("deaf.pid")
        setenv(CodexCLI.override, program.path, 1)
        setenv("AAW_DEAF_PID", pidFile.path, 1)
        defer { unsetenv("AAW_DEAF_PID") }

        let song = try workspaceAndProject()
        let model = try SongModel(url: song)
        let agent = model.agent
        agent.send("hello")
        wait("the turn to start") { agent.working && FileManager.default.fileExists(atPath: pidFile.path) }
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0, "the stand-in runs once the turn starts")

        // What the app does when it quits with a turn in flight.
        model.close()

        XCTAssertEqual(kill(pid, 0), -1,
                       "a turn that ignores SIGTERM is gone when the song closes: one left running goes on editing with no window open")
    }

    func testAConversationKeepsItsThreadAndResumesIt() throws {
        let song = try workspaceAndProject()
        let model = try SongModel(url: song)
        defer { model.close() }
        let agent = model.agent

        agent.send("first short")
        wait("the first turn") { !agent.working }
        let id = try XCTUnwrap(agent.currentID)
        let thread = "01a27b72-99a0-7e01-a17b-c111da243f92"
        XCTAssertEqual(ThreadList(project: song.deletingLastPathComponent())[id]?.agent, thread,
                       "Codex's own thread is kept beside the conversation in the project's list")

        agent.send("second short")
        wait("the second turn") { !agent.working }
        let second = try XCTUnwrap(try starts().dropFirst().first)
        XCTAssertEqual(second.firstIndex(of: "resume").map { second[$0 + 1] }, thread)
        XCTAssertEqual(second.last?.hasPrefix("You are the agent"), false,
                       "the panel's instructions are the head of a thread's first message only")

        // Opened again after the app has quit, the conversation still
        // resumes by the thread Codex gave it.
        model.close()
        let again = try SongModel(url: song)
        defer { again.close() }
        XCTAssertEqual(again.agent.currentID, id)
        again.agent.send("third short")
        wait("the third turn") { !again.agent.working }
        let third = try XCTUnwrap(try starts().dropFirst(2).first)
        XCTAssertEqual(third.firstIndex(of: "resume").map { third[$0 + 1] }, thread)
    }

    func testCodexMissingIsSaid() throws {
        setenv(CodexCLI.override, scratch.appendingPathComponent("no such program").path, 1)
        let song = try workspaceAndProject()
        let model = try SongModel(url: song)
        defer { model.close() }
        let agent = model.agent
        agent.send("hello")
        wait("the failure") { !agent.working }
        guard case .failed = agent.status else { return XCTFail("\(agent.status)") }
        guard case .note(_, let text)? = agent.entries.last else { return XCTFail("no note") }
        XCTAssertTrue(text.hasPrefix("Codex could not be started"), text)
    }
}

extension AgentEvent {
    /// The event in a line, for the tests to read.
    var description: String {
        switch self {
        case .started(let id): "started \(id)"
        case .ready(let commands): "ready \(commands?.map(\.name).joined(separator: ",") ?? "-")"
        case .said(let text, let final): "\(final ? "said" : "says") \(text)"
        case .activity(let use, let name, let summary, let step): "runs \(use) \(name) \(summary) · \(step.kind) \(step.label)"
        case .finished(let use, let output, let ok):
            "\(ok ? "done" : "failed") \(use) → \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .asks(let request, let tool, _): "asks \(request) \(tool)"
        case .note(let text): "note \(text)"
        case .ended(let error): "ended" + (error.map { " ✗ \($0)" } ?? "")
        case .failed(let reason): "could not start: \(reason)"
        case .exited(let status, _): "exited \(status)"
        }
    }
}
