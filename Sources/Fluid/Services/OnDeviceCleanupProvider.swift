import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Cleans up dictation with models that run on this Mac: the one built into macOS, or an open one that the person
/// downloads. It fills the same slot as Fluid Intelligence, in builds that don't include Fluid Intelligence, so cleanup
/// levels, tones and app rules work the same with either.
nonisolated struct OnDeviceCleanupFeature: PrivateAIProviderFeatureProviding {
    let providerID = "on-device-cleanup"
    let providerName = "On-device cleanup"
    let isFluidIntelligence = false
    let promptSelectionID = "__ON_DEVICE_CLEANUP__"
    let selectedModelDefaultsKey = "OnDeviceCleanupSelectedModelID"
    let localModelPathDefaultsKey = "OnDeviceCleanupLocalModelPath"
    let prefixCacheDefaultsKey = "PrivateAIProviderPrefixKVCacheEnabled"
    let boostDefaultsKey = "PrivateAIProviderBoostEnabled"
    let modelDirectoryName = "CleanupModels"

    /// Command Mode's own Apple Intelligence provider uses a different ID, so neither can stand in for the other.
    static let appleIntelligenceID = "apple-intelligence-cleanup"

    /// Turning Apple Intelligence off doesn't remove it from the list, so the choice of cleanup survives that;
    /// `isModelInstalled` says whether a model can run right now.
    static let models: [PrivateAIRegisteredModel] = {
        var models: [PrivateAIRegisteredModel] = []
        if AppleIntelligenceAvailability.isEligible { models.append(Self.appleIntelligence) }
        if CPUArchitecture.isAppleSilicon { models += [Self.qwen, Self.s1Mini] }
        return models
    }()

    /// The most accurate model that fits this Mac.
    static func recommendedModelID(memoryBytes: UInt64) -> String? {
        let fits = memoryBytes >= UInt64(Self.qwen.recommendedMemoryGB ?? 0) << 30
        return Self.models.first { $0.id == (fits ? Self.qwen.id : Self.s1Mini.id) }?.id
    }

    var isAvailable: Bool {
        !Self.models.isEmpty
    }

    /// Apple Intelligence where the Mac has it: it needs no download.
    var defaultModelID: String {
        Self.models.first?.id ?? Self.appleIntelligenceID
    }

    func modelIDs() -> [String] {
        Self.models.map(\.id)
    }

    func model(id: String) -> PrivateAIRegisteredModel? {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Self.models.first { $0.id == id }
    }

    func canonicalModelID(for value: String) -> String? {
        self.model(id: value)?.id
    }

    func isKnownModelID(_ value: String) -> Bool {
        self.model(id: value) != nil
    }

    static let appleIntelligence = PrivateAIRegisteredModel(
        displayName: "Apple Intelligence",
        detail: "Built into macOS",
        isEnabled: true,
        parameterCount: "",
        recommendedMemoryGB: nil,
        artifact: PrivateAIModelArtifact(
            identifier: Self.appleIntelligenceID,
            filename: Self.appleIntelligenceID,
            downloadURL: nil,
            sha256: nil,
            byteCount: nil,
            version: nil
        ),
        presentation: PrivateAIModelPresentation(
            summary: "Built into macOS",
            useCase: "Cleans up dictation with the model already on this Mac. Nothing to download.",
            language: "Multilingual",
            intelligence: 3,
            speed: 3
        ),
        supportedLanguageIDs: AppleIntelligenceAvailability.supportedLanguageIDs
    )

    /// https://huggingface.co/hasanchadaram/dictation-cleanup-qwen3.5-4b-gguf (Apache 2.0)
    static let qwen = PrivateAIRegisteredModel(
        displayName: "Qwen 4B",
        detail: "Open model, made for dictation",
        isEnabled: true,
        parameterCount: "4B",
        recommendedMemoryGB: 16,
        artifact: PrivateAIModelArtifact(
            identifier: "qwen3.5-4b-dictation-cleanup",
            filename: "dictation-cleanup-qwen3.5-4b-q4_k_m.gguf",
            downloadURL: URL(string: "https://huggingface.co/hasanchadaram/dictation-cleanup-qwen3.5-4b-gguf/resolve/"
                + "d2fd182289b51652bad5c0b9f1e1118343f152bf/Qwen3.5-4B.Q4_K_M.gguf"),
            sha256: "d909820f5e6e42b5f3623763f70babdc93ee33aa8f6677ad3ea182f05f3f40dd",
            byteCount: 2_783_446_880,
            version: nil
        ),
        presentation: PrivateAIModelPresentation(
            summary: "Most accurate",
            useCase: "The best at corrections, lists and paragraphs. An open model based on Qwen3.5.",
            language: "English only",
            intelligence: 5,
            speed: 4
        ),
        supportedLanguageIDs: ["en"]
    )

    /// https://huggingface.co/superwhisper/s1-mini-GGUF (Apache 2.0, and it must always be called "S1-mini" by "Superwhisper")
    static let s1Mini = PrivateAIRegisteredModel(
        displayName: "S1-mini",
        detail: "By Superwhisper, made for dictation",
        isEnabled: true,
        parameterCount: "0.6B",
        recommendedMemoryGB: 8,
        artifact: PrivateAIModelArtifact(
            identifier: "s1-mini",
            filename: "s1-mini-q4_k_m.gguf",
            downloadURL: URL(string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/"
                + "34add00a48a2e5d24e5a4ee5405a99620a3a240c/s1-mini-q4_k_m.gguf"),
            sha256: "3b41ebe2502cbd03e811d5d16b022f5ab551eda58d62597d152f89535003c634",
            byteCount: 484_219_808,
            version: nil
        ),
        presentation: PrivateAIModelPresentation(
            summary: "Fastest",
            useCase: "S1-mini by Superwhisper. Small and very quick, with fewer paragraph breaks in long dictation.",
            language: "English only",
            intelligence: 4,
            speed: 5
        ),
        supportedLanguageIDs: ["en"]
    )
}

extension PrivateAIRegisteredModel {
    /// macOS keeps this model, so the app never downloads, updates or deletes it.
    nonisolated var isBuiltIntoMacOS: Bool {
        self.id == OnDeviceCleanupFeature.appleIntelligenceID
    }

    /// Why the model can't run although it was chosen.
    nonisolated var notInstalledMessage: String {
        guard self.isBuiltIntoMacOS else { return PrivateAIModelLoadState.missingModelMessage }
        return AppleIntelligenceAvailability.unavailableReason ?? "Apple Intelligence is unavailable."
    }
}

nonisolated struct OnDeviceCleanupProvider: PrivateAIIntegrationProviding {
    var configuredModelID: String {
        self.selectedModel.id
    }

    var selectedModel: PrivateAIRegisteredModel {
        let feature = OnDeviceCleanupFeature()
        let stored = UserDefaults.standard.string(forKey: feature.selectedModelDefaultsKey) ?? ""
        return feature.model(id: stored) ?? feature.model(id: feature.defaultModelID) ?? .unavailable
    }

    var configuredLocalModelPath: String? {
        self.localModelPath(for: self.selectedModel)
    }

    var modelDirectoryURL: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("FluidVoice", isDirectory: true)
            .appendingPathComponent(OnDeviceCleanupFeature().modelDirectoryName, isDirectory: true)
    }

    var isLocalRuntimeConfigured: Bool {
        self.configuredLocalModelPath != nil
    }

    func expectedLocalModelURL(for model: PrivateAIRegisteredModel) -> URL {
        self.modelDirectoryURL.appendingPathComponent(model.artifact.filename)
    }

    /// The file only gets its final name once it is complete and checked, so its size is proof enough here.
    func localModelPath(for model: PrivateAIRegisteredModel) -> String? {
        guard model.canDownload else { return nil }
        let url = self.expectedLocalModelURL(for: model)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(size) == model.artifact.byteCount
        else { return nil }
        return url.path
    }

    func isModelInstalled(_ model: PrivateAIRegisteredModel) -> Bool {
        guard self.shouldHandleDictation(model: model.id) else { return false }
        return model.isBuiltIntoMacOS ? AppleIntelligenceAvailability.isAvailable : self.localModelPath(for: model) != nil
    }

    func prepareModel(
        _ model: PrivateAIRegisteredModel,
        progressHandler: PrivateAIModelDownloadProgressHandler?
    ) async throws -> URL {
        guard let source = model.artifact.downloadURL, let sha256 = model.artifact.sha256, let byteCount = model.artifact.byteCount else {
            throw AppleIntelligenceCommandError.unavailable
        }
        let destination = self.expectedLocalModelURL(for: model)
        if self.localModelPath(for: model) == nil {
            try await CleanupModelDownloader.download(
                source, to: destination, byteCount: byteCount, sha256: sha256, progress: progressHandler
            )
        }
        return destination
    }

    func shouldHandleDictation(model: String) -> Bool {
        OnDeviceCleanupFeature().isKnownModelID(model)
    }

    func offersCleanupStyles(model: String) -> Bool {
        self.shouldHandleDictation(model: model)
    }

    func writesEmail(model: String) -> Bool {
        self.shouldHandleDictation(model: model)
    }

    func offersEmail(model: String) -> Bool {
        self.shouldHandleDictation(model: model)
    }

    func status(for _: PrivateAIIntegrationService.RuntimeConfiguration) async -> PrivateAIStatus {
        self.status(of: self.selectedModel)
    }

    private func status(of model: PrivateAIRegisteredModel) -> PrivateAIStatus {
        guard !self.isModelInstalled(model) else { return PrivateAIStatus(state: .ready) }
        return PrivateAIStatus(state: model.isBuiltIntoMacOS ? .unavailable : .missingModel, message: model.notInstalledMessage)
    }

    /// Only a downloaded model takes the app's memory. macOS loads and frees Apple Intelligence itself.
    func loadedModelState() async -> PrivateAIIntegrationService.LoadedModelState? {
        await DownloadedCleanupRuntime.shared.loadedModelID.map { .init(modelID: $0, state: .ready, message: nil) }
    }

    func residencySnapshot() async throws -> MeetingResidentModel? {
        await DownloadedCleanupRuntime.shared.loadedModelID.map { MeetingResidentModel(id: $0, configuration: "") }
    }

    func restoreResidency(_ resident: MeetingResidentModel) async throws {
        // A model that was replaced or deleted during the meeting stays out of memory.
        let model = self.selectedModel
        guard model.id == resident.id, let path = self.localModelPath(for: model) else { return }
        try await DownloadedCleanupRuntime.shared.prepare(modelID: model.id, path: path)
    }

    func loadModel(_ model: PrivateAIRegisteredModel) async throws -> PrivateAIStatus {
        if let path = self.localModelPath(for: model) {
            try await DownloadedCleanupRuntime.shared.prepare(modelID: model.id, path: path)
        } else if model.isBuiltIntoMacOS {
            await DownloadedCleanupRuntime.shared.unload()
        }
        return self.status(of: model)
    }

    /// Gets the model and its instructions ready while the person is still speaking.
    func prewarmDictation() async {
        let model = self.selectedModel
        if let path = self.localModelPath(for: model) {
            try? await DownloadedCleanupRuntime.shared.prepare(modelID: model.id, path: path)
            return
        }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *), model.isBuiltIntoMacOS, AppleIntelligenceAvailability.isAvailable {
            await AppleIntelligenceCleanupSessions.shared.prewarm()
        }
        #endif
    }

    func unloadCachedRuntime(reason _: String) async {
        await DownloadedCleanupRuntime.shared.unload()
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            await AppleIntelligenceCleanupSessions.shared.discard()
        }
        #endif
    }

    func shutdownForTermination() async {
        await DownloadedCleanupRuntime.shared.shutDown()
        await self.unloadCachedRuntime(reason: "termination")
    }

    func enhanceDictation(
        _ inputText: String,
        runtime: PrivateAIIntegrationService.RuntimeConfiguration,
        context: PrivateAIIntegrationService.AppContext,
        maxOutputTokens _: Int
    ) async throws -> PrivateAIIntegrationService.EnhancementResult {
        let model = OnDeviceCleanupFeature().model(id: runtime.model) ?? self.selectedModel
        let prompt = OnDeviceCleanupPrompt(style: context.dictationStyle)
        let start = ContinuousClock.now
        let text = try await OnDeviceCleanupPrompt.cleanUp(inputText) {
            try await self.reply(to: $0, prompt: prompt, from: model)
        }
        let elapsed = (ContinuousClock.now - start) / .milliseconds(1)
        return PrivateAIIntegrationService.EnhancementResult(
            outputText: text,
            backendKind: model.isBuiltIntoMacOS ? "apple-intelligence" : "llama.cpp",
            latencyMilliseconds: Int(elapsed.rounded())
        )
    }

    /// The cleaned-up text, or nil when the model wrote something else.
    private func reply(to text: String, prompt: OnDeviceCleanupPrompt, from model: PrivateAIRegisteredModel) async throws -> String? {
        guard model.isBuiltIntoMacOS else {
            guard let path = self.localModelPath(for: model) else { throw MissingModelError() }
            return try await DownloadedCleanupRuntime.shared.cleanUp(text, prompt: prompt, modelID: model.id, path: path)
        }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *), AppleIntelligenceAvailability.isAvailable {
            return try await AppleIntelligenceCleanupSessions.shared.cleanUp(text, prompt: prompt)
        }
        #endif
        throw AppleIntelligenceCommandError.unavailable
    }

    private struct MissingModelError: LocalizedError {
        var errorDescription: String? {
            PrivateAIModelLoadState.missingModelMessage
        }
    }
}

#if canImport(FoundationModels)
/// Keeps one session ready for the next dictation. A session is used once: a kept one would carry every earlier
/// dictation into the next, and slow it down.
@available(macOS 27.0, *)
private actor AppleIntelligenceCleanupSessions {
    static let shared = AppleIntelligenceCleanupSessions()

    /// The on-device model. Apple's cloud model is a separate type, so dictation never leaves this Mac.
    private let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
    private var ready: (prompt: OnDeviceCleanupPrompt, session: LanguageModelSession)?
    /// The app being dictated into is settled only when dictation stops, so the last style used is the best guess.
    private var lastPrompt = OnDeviceCleanupPrompt.balanced

    func prewarm() {
        if self.ready?.prompt != self.lastPrompt {
            self.ready = (self.lastPrompt, self.makeSession(self.lastPrompt))
        }
        self.ready?.session.prewarm()
    }

    func discard() {
        self.ready = nil
    }

    func cleanUp(_ transcript: String, prompt: OnDeviceCleanupPrompt) async throws -> String? {
        let session = self.takeSession(prompt)
        let options = GenerationOptions(
            samplingMode: .greedy,
            maximumResponseTokens: OnDeviceCleanupPrompt.maximumResponseTokens(for: transcript)
        )
        do {
            let reply = try await session.respond(to: OnDeviceCleanupPrompt.message(for: transcript), options: options)
            return OnDeviceCleanupPrompt.accepted(reply: reply.content, for: transcript)
        } catch let error as LanguageModelError {
            switch error {
            // The model declined this text or doesn't know its language.
            case .guardrailViolation, .refusal, .unsupportedLanguageOrLocale: return nil
            default: throw error
            }
        }
    }

    private func takeSession(_ prompt: OnDeviceCleanupPrompt) -> LanguageModelSession {
        self.lastPrompt = prompt
        defer { self.ready = nil }
        if let ready = self.ready, ready.prompt == prompt { return ready.session }
        return self.makeSession(prompt)
    }

    private func makeSession(_ prompt: OnDeviceCleanupPrompt) -> LanguageModelSession {
        func text(_ string: String) -> [Transcript.Segment] {
            [.text(.init(content: string))]
        }
        var entries: [Transcript.Entry] = [.instructions(.init(segments: text(prompt.instructions), toolDefinitions: []))]
        for example in prompt.examples {
            entries.append(.prompt(.init(segments: text(OnDeviceCleanupPrompt.message(for: example.said)))))
            entries.append(.response(.init(assetIDs: [], segments: text(example.written))))
        }
        return LanguageModelSession(model: self.model, tools: [], transcript: Transcript(entries: entries))
    }
}
#endif
