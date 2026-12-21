import Foundation
import MediaPipeTasksGenAI
import MediaPipeTasksGenAIC

struct InferenceModel {
    private(set) var inference: LlmInference
    /// Shared by the sessions of this engine.
    let lane = EngineLane()

    init(modelPath: String,
         maxTokens: Int,
         supportedLoraRanks: [Int]? = nil,
         maxNumImages: Int = 0,
         preferredBackend: PreferredBackend? = nil,
         supportAudio: Bool = false) throws {

        // Use modelPath directly - MediaPipe can handle bundle paths, Documents paths, etc.
        // No need to transform the path - it's already correct from the caller
        let llmOptions = LlmInference.Options(modelPath: modelPath)

        llmOptions.maxTokens = maxTokens
        llmOptions.waitForWeightUploads = true

        if let supportedLoraRanks = supportedLoraRanks {
            llmOptions.supportedLoraRanks = supportedLoraRanks
        }

        if maxNumImages > 0 {
            llmOptions.maxImages = maxNumImages
        }

        // Set preferred backend (exposed in MediaPipe 0.10.33)
        if let backend = preferredBackend {
            switch backend {
            case .gpu:
                llmOptions.preferredBackend = .gpu
            case .cpu:
                llmOptions.preferredBackend = .cpu
            case .npu:
                break  // NPU not supported on iOS
            }
        }

        // Enable audio modality if requested
        if supportAudio {
            llmOptions.enableAudioModality = true
        }

        self.inference = try LlmInference(options: llmOptions)
    }

    // Access to metrics
    var metrics: LlmInference.Metrics {
        return inference.metrics
    }
}

extension InferenceSession {
    convenience init(model: InferenceModel,
                     temperature: Float,
                     randomSeed: Int,
                     topk: Int,
                     topP: Double? = nil,
                     loraPath: String? = nil,
                     enableVisionModality: Bool = false,
                     enableAudioModality: Bool = false) throws {

        let options = LlmInference.Session.Options()
        options.temperature = temperature
        options.randomSeed = randomSeed
        options.topk = topk

        if let topP = topP {
            options.topp = Float(topP)
        }

        if let loraPath = loraPath {
            options.loraPath = loraPath
        }

        options.enableVisionModality = enableVisionModality
        options.enableAudioModality = enableAudioModality

        try self.init(lane: model.lane) {
            try LlmInference.Session(llmInference: model.inference, options: options)
        }
    }
}

extension LlmInference.Session: NativeSession {
    func add(text: String) throws {
        do {
            try addQueryChunk(inputText: text)
        } catch GenAiInferenceError.failedToAddQueryToSession(_, let message) {
            // The error carries the whole prompt, whose words must not decide
            // what the error is.
            throw GenAiInferenceError.failedToAddQueryToSession(
                "\(text.count) characters", message)
        }
    }

    func add(image: CGImage) throws { try addImage(image: image) }

    func add(audio: Data) throws { try addAudio(audio: audio) }

    func cloned() throws -> any NativeSession { try clone() }
}
