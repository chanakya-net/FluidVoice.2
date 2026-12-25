import Foundation

/// Cleans up dictation with a downloaded model, inside this app. The model stays loaded until the app unloads it.
actor DownloadedCleanupRuntime {
    static let shared = DownloadedCleanupRuntime()

    /// Reading and writing block for as long as they take, so they get a thread of their own.
    private let queue = DispatchSerialQueue(label: "com.fluidvoice.cleanup-model", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        self.queue.asUnownedSerialExecutor()
    }

    /// Room for every level's prompt and one piece of dictation, twice: read, then written.
    private static let contextTokens = 6144
    /// The prompts stay in memory. Each dictation is written after a copy of one, which is then thrown away.
    private static let workingSequence: Int32 = 0

    private var loaded: (modelID: String, model: LlamaTextModel)?
    private var promptLengths: [OnDeviceCleanupPrompt: Int] = [:]
    /// The app being dictated into is settled only when dictation stops, so the last style used is the best guess.
    private var lastPrompt = OnDeviceCleanupPrompt.balanced

    private var isShutDown = false

    var loadedModelID: String? {
        self.loaded?.modelID
    }

    /// Loads the model and reads the likeliest prompt, so a dictation only waits for its own words.
    func prepare(modelID: String, path: String) throws {
        let model = try self.model(modelID, path: path)
        _ = try self.promptLength(self.lastPrompt, format: .init(modelID: modelID), in: model)
    }

    /// The app is quitting. llama.cpp aborts the process if a model is still loaded when it exits, so work that was
    /// already on its way here must not load one again.
    func shutDown() {
        self.isShutDown = true
        self.unload()
    }

    func unload() {
        self.loaded = nil
        self.promptLengths = [:]
    }

    func cleanUp(_ transcript: String, prompt: OnDeviceCleanupPrompt, modelID: String, path: String) throws -> String? {
        self.lastPrompt = prompt
        let model = try self.model(modelID, path: path)
        let format = DownloadedCleanupFormat(modelID: modelID)
        // Only the app writes chat markers. One that was dictated is read as plain text.
        let tokens = model.tokens(format.message(for: transcript, prompt: prompt), readsMarkers: false)
            + model.tokens(DownloadedCleanupFormat.replyStart, readsMarkers: true)
        let limit = tokens.count * 2 + 128
        do {
            var start = try self.promptLength(prompt, format: format, in: model)
            if self.promptLengths.values.reduce(0, +) + tokens.count + limit > model.contextTokens {
                self.forgetPrompts(except: prompt, in: model)
                // Hardly possible: about 200 words that take thousands of tokens are not prose to clean up.
                guard start + tokens.count + limit <= model.contextTokens else { return nil }
            }
            model.copy(Self.sequence(prompt), to: Self.workingSequence)
            defer { model.clear(Self.workingSequence) }
            try model.read(tokens, into: Self.workingSequence, after: start)
            start += tokens.count
            let reply = try model.write(in: Self.workingSequence, after: start, limit: limit)
            return OnDeviceCleanupPrompt.accepted(reply: reply, for: transcript)
        } catch LlamaTextModel.Failure.unusableReply {
            return nil
        } catch let failure as LlamaTextModel.Failure {
            // What the model holds is unknown now, so the next dictation starts from a fresh one.
            self.unload()
            throw failure
        }
    }

    private func model(_ modelID: String, path: String) throws -> LlamaTextModel {
        guard !self.isShutDown else { throw CancellationError() }
        if let loaded = self.loaded, loaded.modelID == modelID { return loaded.model }
        // Free the old model first: two at once may not fit in memory.
        self.unload()
        let model = try LlamaTextModel(path: path, contextTokens: Self.contextTokens, sequences: OnDeviceCleanupPrompt.allCases.count + 1)
        self.loaded = (modelID, model)
        return model
    }

    private func promptLength(
        _ prompt: OnDeviceCleanupPrompt,
        format: DownloadedCleanupFormat,
        in model: LlamaTextModel
    ) throws -> Int {
        if let length = self.promptLengths[prompt] { return length }
        let tokens = model.tokens(format.opening(prompt), readsMarkers: true)
        // An earlier, cancelled read may have left part of it.
        model.clear(Self.sequence(prompt))
        try model.read(tokens, into: Self.sequence(prompt), after: 0)
        self.promptLengths[prompt] = tokens.count
        return tokens.count
    }

    private func forgetPrompts(except kept: OnDeviceCleanupPrompt, in model: LlamaTextModel) {
        for prompt in self.promptLengths.keys where prompt != kept {
            model.clear(Self.sequence(prompt))
            self.promptLengths[prompt] = nil
        }
    }

    private static func sequence(_ prompt: OnDeviceCleanupPrompt) -> Int32 {
        switch prompt {
        case .light: 1
        case .balanced: 2
        case .organized: 3
        case .email: 4
        }
    }
}

/// How each downloaded model wants its input. All of them use Qwen's chat markers.
nonisolated enum DownloadedCleanupFormat: Equatable {
    /// The app's own instructions and examples.
    case instructed
    /// S1-mini reads no instructions. It was trained on one fixed text and a line of settings, and goes wrong with others.
    case s1Mini

    init(modelID: String) {
        self = modelID == OnDeviceCleanupFeature.s1Mini.id ? .s1Mini : .instructed
    }

    /// Everything before the person's message: instructions, examples, and the start of their turn.
    func opening(_ prompt: OnDeviceCleanupPrompt) -> String {
        switch self {
        case .instructed:
            let examples = prompt.examples.map {
                Self.turn("user", OnDeviceCleanupPrompt.message(for: $0.said)) + Self.turn("assistant", $0.written)
            }
            return Self.turn("system", prompt.instructions) + examples.joined() + "<|im_start|>user\n"
        case .s1Mini:
            return Self.turn("system", Self.s1MiniInstructions) + "<|im_start|>user\n"
        }
    }

    func message(for transcript: String, prompt: OnDeviceCleanupPrompt) -> String {
        switch self {
        case .instructed: OnDeviceCleanupPrompt.message(for: transcript)
        case .s1Mini: "\(Self.s1MiniSettings(prompt))\n\(transcript)"
        }
    }

    /// The empty thought tells the model to write the text right away.
    static let replyStart = "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"

    private static func turn(_ role: String, _ text: String) -> String {
        "<|im_start|>\(role)\n\(text)<|im_end|>\n"
    }

    private static let s1MiniInstructions = """
    You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, \
    structure, and context settings; clean the transcript to match those settings and output only the cleaned text.
    """

    /// It knows only these settings, so Balanced and Organized are the same to it.
    private static func s1MiniSettings(_ prompt: OnDeviceCleanupPrompt) -> String {
        switch prompt {
        case .light: "[Styling: semi-formal] [Structure: prose] [Context: general]"
        case .balanced, .organized: "[Styling: semi-formal] [Structure: lists] [Context: general]"
        case .email: "[Styling: semi-formal] [Structure: prose] [Context: email]"
        }
    }
}
