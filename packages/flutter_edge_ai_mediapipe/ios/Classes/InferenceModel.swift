import Foundation
import MediaPipeTasksGenAI
import MediaPipeTasksGenAIC

struct InferenceModel {
    private(set) var inference: LlmInference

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

final class InferenceSession {
    private let session: LlmInference.Session

    init(inference: LlmInference,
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

        // Initialize session with proper error handling for Gemma 3n
        do {
            let newSession = try LlmInference.Session(llmInference: inference, options: options)
            // Force initial token processing to ensure input*pos is properly set
            _ = try newSession.sizeInTokens(text: " ")
            self.session = newSession
        } catch {
            // Fallback: retry with minimal configuration for Gemma 3n compatibility
            let fallbackOptions = LlmInference.Session.Options()
            fallbackOptions.temperature = temperature
            fallbackOptions.randomSeed = randomSeed
            fallbackOptions.topk = topk
            fallbackOptions.enableVisionModality = enableVisionModality
            fallbackOptions.enableAudioModality = enableAudioModality

            if let topP = topP {
                fallbackOptions.topp = Float(topP)
            }
            if let loraPath = loraPath {
                fallbackOptions.loraPath = loraPath
            }
            self.session = try LlmInference.Session(llmInference: inference, options: fallbackOptions)
        }
    }

    func sizeInTokens(prompt: String) throws -> Int {
        return try session.sizeInTokens(text: prompt)
    }

    func addQueryChunk(prompt: String) throws {
        try session.addQueryChunk(inputText: prompt)
    }

    func addImage(image: CGImage) throws {
        try session.addImage(image: image)
    }

    func addAudio(audio: Data) throws {
        try session.addAudio(audio: audio)
    }

    // MediaPipe aborts the process ("Check failed:
    // !rolled_back_token_id.empty()", at the next decode) when a cancel reaches
    // a generation within milliseconds of its start, as measured on Android,
    // whose executor is the same C++. So a cancel asked for while a generation
    // runs but has reported nothing yet is held and sent with its first
    // partial result; a generation that ends first needs none. A prefill
    // cannot be interrupted anyway, so the stop still takes effect at the
    // first decode step. Any other cancel is sent at once.
    private let cancelLock = NSLock()
    private var generating = false
    private var reported = false
    private var cancelHeld = false

    func cancelGeneration() throws {
        cancelLock.lock()
        let hold = generating && !reported
        if hold { cancelHeld = true }
        cancelLock.unlock()
        if !hold { try session.cancelGenerateResponseAsync() }
    }

    private func generationStarted() {
        cancelLock.lock()
        generating = true
        reported = false
        cancelHeld = false
        cancelLock.unlock()
    }

    /// A partial result arrived; true when a held cancel is to be sent now.
    private func generationReported() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        let send = generating && cancelHeld
        reported = true
        cancelHeld = false
        return send
    }

    private func generationEnded() {
        cancelLock.lock()
        generating = false
        cancelHeld = false
        cancelLock.unlock()
    }

    // Clone session (GPU models only)
    func clone() throws -> InferenceSession {
        let clonedSession = try session.clone()
        return InferenceSession(wrapping: clonedSession)
    }

    // Private initializer for wrapping existing session (used by clone)
    private init(wrapping session: LlmInference.Session) {
        self.session = session
    }

    func generateResponse(prompt: String? = nil) throws -> String {
        if let prompt = prompt {
            try session.addQueryChunk(inputText: prompt)
        }
        let response = try session.generateResponse()
        return response
    }

    @available(iOS 13.0.0, *)
    func generateResponseAsync(prompt: String? = nil) throws -> AsyncThrowingStream<String, any Error> {
        if let prompt = prompt {
            try session.addQueryChunk(inputText: prompt)
        }

        // MediaPipe's stream starts its predict as it is built, so the
        // generation has started when this returns: the platform call is
        // answered only then. The outer stream sees each partial result, for
        // the held cancel above.
        generationStarted()
        let inner = session.generateResponseAsync()
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await partialResult in inner {
                        if self.generationReported() {
                            try? self.session.cancelGenerateResponseAsync()
                        }
                        continuation.yield(partialResult)
                    }
                    self.generationEnded()
                    continuation.finish()
                } catch {
                    self.generationEnded()
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // Access to session metrics
    var metrics: LlmInference.Session.Metrics {
        return session.metrics
    }
}
