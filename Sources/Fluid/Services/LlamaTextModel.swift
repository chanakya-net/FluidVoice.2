import Foundation
import llama

/// One GGUF model loaded with llama.cpp. Not thread-safe: its owner calls it from one place at a time.
nonisolated final class LlamaTextModel {
    enum Failure: LocalizedError {
        case cannotLoad
        case cannotProcess
        /// The model was still writing at the limit, or wrote something that isn't text. The model itself is fine.
        case unusableReply

        var errorDescription: String? {
            switch self {
            case .cannotLoad: "The cleanup model could not be loaded. There may not be enough free memory."
            case .cannotProcess, .unusableReply: "The cleanup model stopped working. Try again."
            }
        }
    }

    private let model: OpaquePointer
    private let context: OpaquePointer
    private let batch: OpaquePointer
    private let sampler: UnsafeMutablePointer<llama_sampler>
    private let vocabulary: OpaquePointer
    private let batchCapacity: Int
    let contextTokens: Int

    /// `sequences` is how many texts the model can keep in memory at once, sharing `contextTokens`.
    init(path: String, contextTokens: Int, sequences: Int) throws {
        Self.startOnce
        var modelOptions = llama_model_default_params()
        modelOptions.n_gpu_layers = -1
        guard let model = llama_model_load_from_file(path, modelOptions) else { throw Failure.cannotLoad }
        var options = llama_context_default_params()
        options.n_ctx = UInt32(contextTokens)
        options.n_batch = 2048
        options.n_ubatch = 512
        options.n_seq_max = UInt32(sequences)
        // Copies of a text then share its memory instead of each getting a fixed part of the context.
        options.kv_unified = true
        guard let context = llama_init_from_model(model, options) else {
            llama_model_free(model)
            throw Failure.cannotLoad
        }
        let batch = llama_batch_ext_init(context)
        let sampler = llama_sampler_init_greedy()
        guard let batch, let sampler, let vocabulary = llama_model_get_vocab(model) else {
            if let sampler { llama_sampler_free(sampler) }
            if let batch { llama_batch_ext_free(batch) }
            llama_free(context)
            llama_model_free(model)
            throw Failure.cannotLoad
        }
        self.model = model
        self.context = context
        self.batch = batch
        self.sampler = sampler
        self.vocabulary = vocabulary
        self.batchCapacity = Int(llama_n_batch(context))
        self.contextTokens = Int(llama_n_ctx(context))
    }

    deinit {
        llama_sampler_free(self.sampler)
        llama_batch_ext_free(self.batch)
        llama_free(self.context)
        llama_model_free(self.model)
    }

    private static let startOnce: Void = {
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }()

    /// `readsMarkers` is false for text that people wrote, so nothing in it can act as a chat marker.
    func tokens(_ text: String, readsMarkers: Bool) -> [llama_token] {
        let count = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(count) + 8)
        let written = llama_tokenize(self.vocabulary, text, count, &tokens, Int32(tokens.count), false, readsMarkers)
        return Array(tokens.prefix(Int(max(0, written))))
    }

    /// Reads tokens into a sequence, after `position` tokens that are already there.
    func read(_ tokens: [llama_token], into sequence: Int32, after position: Int) throws {
        var done = 0
        while done < tokens.count {
            try Task.checkCancellation()
            llama_batch_ext_clear(self.batch)
            let end = min(tokens.count, done + self.batchCapacity)
            for index in done..<end {
                let slot = llama_batch_ext_add_token(self.batch, sequence, tokens[index])
                var place = llama_pos(position + index)
                guard slot >= 0, llama_batch_ext_set_pos(self.batch, slot, &place) else { throw Failure.cannotProcess }
                if index == tokens.count - 1 { _ = llama_batch_ext_set_output_logits(self.batch, slot, true) }
            }
            guard llama_process(self.context, LLAMA_PROCESS_TYPE_DECODE, self.batch) == 0 else { throw Failure.cannotProcess }
            done = end
        }
    }

    func clear(_ sequence: Int32) {
        _ = llama_memory_seq_rm(llama_get_memory(self.context), sequence, -1, -1)
    }

    func copy(_ source: Int32, to target: Int32) {
        self.clear(target)
        llama_memory_seq_cp(llama_get_memory(self.context), source, target, -1, -1)
    }

    /// Writes the likeliest continuation of what was just read into `sequence`, until the model ends its turn.
    func write(in sequence: Int32, after position: Int, limit: Int) throws -> String {
        var bytes: [UInt8] = []
        var piece = [CChar](repeating: 0, count: 256)
        for step in 0..<limit {
            let token = llama_sampler_sample(self.sampler, self.context, -1)
            if llama_vocab_is_eog(self.vocabulary, token) {
                guard let text = String(bytes: bytes, encoding: .utf8) else { throw Failure.unusableReply }
                return text
            }
            var length = llama_token_to_piece(self.vocabulary, token, &piece, Int32(piece.count), 0, false)
            if length < 0 {
                // It answers with the size it needs.
                piece = [CChar](repeating: 0, count: Int(-length))
                length = llama_token_to_piece(self.vocabulary, token, &piece, Int32(piece.count), 0, false)
            }
            bytes += piece.prefix(Int(max(0, length))).map(UInt8.init(bitPattern:))
            try self.read([token], into: sequence, after: position + step)
        }
        throw Failure.unusableReply
    }
}
