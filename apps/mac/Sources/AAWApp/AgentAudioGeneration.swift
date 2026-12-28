import Foundation

/// Simple generation requests can run in the app, using the existing
/// account and agent budget even when the chat process cannot go online.
enum AgentAudioGeneration {
    case needsDescription
    case generate(GenerateRequest)

    private static let command = try! NSRegularExpression(
        pattern: #"^(?:(?:please|(?:could|can|would) you)\s+)*(?:generate|create|make)\s+(?:me\s+)?(?:(?:an?|some)\s+)?(?:(\d+(?:\.\d+)?)\s*[- ]?\s*(seconds?|secs?|bars?)\s+)?(?:(audio clip|audio loop|audio|sound effect|sound|loop)\b(?:\s*[:–—]\s*|\s+|[.!?]+$|$)(.*)|(.+?)\s+(sound effect|sound|loop)[.!?]*)$"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let agentDirected = #"^(?:instructions?|a guide|steps|a tutorial|when|how|only)\b|\b(?:using|via|don['’]t|do not|no (?:clip|placement)|sample only|(?:without|instead of) (?:adding|placing|inserting)|(?:with|from) (?:sound(?=\s*[.!?]*$)|sound (?:plugin|model)|elevenlabs|audiogen|suno|udio|stable audio)|(?:onto|into|on) (?:the |a |my )?(?:track|timeline)|at (?:beat|bar))\b|(?:[.!?]\s+|\b(?:and|then)\s+)(?:add|put|place|insert|drop|leave|keep|load|move|mix|trim|mute|save|export)\b|@"#

    static func parse(_ message: String) -> Self? {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = command.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let prefixed = match.range(at: 3).location != NSNotFound
        guard let kindRange = Range(match.range(at: prefixed ? 3 : 6), in: text),
              let promptRange = Range(match.range(at: prefixed ? 4 : 5), in: text) else { return nil }
        let kind = text[kindRange].lowercased()
        var prompt = String(text[promptRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Let the agent interpret explicit providers, destinations, and
        // multi-step edits that need more than the default timeline landing.
        guard prompt.range(of: agentDirected, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        for prefix in ["that sounds like ", "of ", "with "] where prompt.lowercased().hasPrefix(prefix) {
            prompt = String(prompt.dropFirst(prefix.count))
            break
        }
        let subject = prompt.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !["", "of", "with", "please", "that sounds like"].contains(subject.lowercased()) else { return .needsDescription }

        var request = GenerateRequest()
        request.text = prompt
        if kind.hasSuffix("loop") { request.kind = .loop }
        if let amountRange = Range(match.range(at: 1), in: text),
           let amount = Double(text[amountRange]),
           let unitRange = Range(match.range(at: 2), in: text) {
            let bars = text[unitRange].lowercased().hasPrefix("bar")
            switch (request.kind, bars) {
            case (.loop, true): request.bars = amount
            case (.sound, false): request.soundSeconds = amount
            default: return nil
            }
        }
        return .generate(request)
    }

    /// Also reaches resumed agent conversations, including requests whose
    /// provider, attachment, or placement needs the agent to interpret it.
    static let guidance = """
    When the person asks to generate audio, including a sound, loop or music, make original audio with an available audio generation tool and place the result as an audio clip in this project during the same turn. Use Sound when available for generic requests. Honor an explicitly requested provider when available. The app's configured ElevenLabs workflow uses `daw generate sound . PROMPT` for sounds and loops (use `--loop --bars N` for a loop), or `daw generate music . PROMPT --seconds N` when an ElevenLabs music model is requested. Use the returned sample_id. For a tool that returns an authorized local audio file, use `daw samples import FILE --project . --id ID` first. Place it with `daw audio add . TRACK ID --at BEAT`, on the requested or selected audio track, or make one with `daw track add . TRACK --type audio`. Use the requested beat or the start offset supplied by the app. Follow a request to keep it as a sample only. If the description or access to the requested provider is missing, ask for the description or explain what access is needed. Only report an insertion after it succeeds.
    """
}
