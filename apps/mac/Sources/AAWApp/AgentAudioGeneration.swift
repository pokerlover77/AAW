/// The chat model decides whether a request calls for generation. The app
/// supplies the current destination for both new and resumed conversations.
enum AgentAudioGeneration {
    static func context(cue: Double, trackID: String?) -> String {
        let destination = trackID.map { "the selected audio track with ID \($0)" } ?? "a new audio track"
        return """
        Audio generation and placement in this project:
        Interpret requests for new audio from the person's words and earlier turns. For example, “make me a rain sound” and “generate audio” with a description in the conversation both ask for generation. Ask what to make if there is no description. A question about how generation works calls for an answer.
        For an original sound, ambience, speech, or instrumental music, discover and use ChatGPT Sound (`audiogen:generate-audio`). Follow the skill's generation and file delivery steps to save the resulting WAV locally. Honor a different provider only when the person explicitly requests it and it is available. If Sound access or file delivery is unavailable, explain what is missing without switching providers.
        Insert the resulting audio clip during the same turn unless the person asks to keep it as a sample only. Use `daw samples import FILE --project . --id ID` with the local WAV and a fresh sample ID. Use `daw audio add . TRACK ID --at BEAT` to place it. Create a track if needed with `daw track add . TRACK --type audio`. Use the person's requested destination or default to \(destination) at beat \(cue), in quarter-note beats from the start. Report the placement after the edit succeeds.
        """
    }
}
