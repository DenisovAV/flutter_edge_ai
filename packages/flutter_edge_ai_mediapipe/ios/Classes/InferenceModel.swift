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
    // runs but has reported no text yet is held and sent with its first text;
    // a generation that ends first needs none. A prefill cannot be interrupted
    // anyway, so the stop still takes effect at the first decode step. A
    // cancel after the first text is sent at once; one with no generation
    // running is dropped: it stops nothing, and MediaPipe would discard the
    // input already added for the next turn. Each generation keeps its own
    // state: a held cancel goes only to the generation it was held for, and a
    // start that fails gives the previous generation back. MediaPipe's cancel
    // is never called under the lock.
    final class Generation {
        fileprivate var running = true
        fileprivate var reported = false
        fileprivate var held = false
        /// The cancels sent while it ran, less those that failed: with one,
        /// the error MediaPipe ends its stream with is the stop, not a failure.
        fileprivate var cancelsSent = 0
        fileprivate var previous: Generation?

        fileprivate init(previous: Generation?) {
            self.previous = previous
        }
    }

    private let cancelLock = NSLock()
    private var currentGeneration: Generation?

    /// Marks a generation as starting, before any stop can reach it: called on
    /// the main thread, where the stops arrive, before the start leaves it.
    func beginGeneration() -> Generation {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        let g = Generation(previous: currentGeneration)
        currentGeneration = g
        return g
    }

    /// The start of [g] failed: the generation before it is current again.
    /// A cancel held for [g] was meant for what runs, so it passes to that
    /// generation: held while it has reported nothing, sent now once it has.
    func generationRefused(_ g: Generation) {
        if let back = refuse(g) { sendHeldCancel(for: back) }
    }

    /// The generation a held cancel is to be sent to now, or nil.
    private func refuse(_ g: Generation) -> Generation? {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        let wasHeld = g.held
        g.running = false
        g.held = false
        let back = g.previous
        if currentGeneration === g {
            currentGeneration = back
        } else {
            // A later generation began meanwhile: it now follows the one
            // before [g].
            var n = currentGeneration
            while let m = n, m.previous !== g { n = m.previous }
            n?.previous = back
        }
        g.previous = nil
        guard wasHeld, let back = back, back.running else { return nil }
        if back.reported {
            back.cancelsSent += 1
            return back
        }
        back.held = true
        return nil
    }

    /// [g]'s cancel, already counted in it.
    private func sendCancel(for g: Generation) throws {
        do {
            try session.cancelGenerateResponseAsync()
        } catch {
            cancelLock.lock()
            g.cancelsSent -= 1
            cancelLock.unlock()
            throw error
        }
    }

    private func sendHeldCancel(for g: Generation) {
        do {
            try sendCancel(for: g)
        } catch {
            print("[flutter_edge_ai_mediapipe] WARNING: a held cancel failed: \(error)")
        }
    }

    func cancelGeneration() throws {
        cancelLock.lock()
        var target: Generation?
        var idle = true
        if let g = currentGeneration, g.running {
            idle = false
            if g.reported {
                target = g
                g.cancelsSent += 1
            } else {
                g.held = true
            }
        }
        cancelLock.unlock()
        if let target = target { try sendCancel(for: target) }
        #if DEBUG
        if idle {
            print("[flutter_edge_ai_mediapipe] A stop with no generation running stops nothing; not sent")
        }
        #endif
    }

    /// [g] reported text; true when its held cancel is to be sent now. A
    /// generation reporting text is the one MediaPipe runs, even when a later
    /// one has begun and not started yet.
    private func generationReported(_ g: Generation) -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        guard g.running else { return false }
        let send = g.held
        g.reported = true
        g.held = false
        if send { g.cancelsSent += 1 }
        return send
    }

    /// How [g]'s stream failed: before any text (a start MediaPipe refused),
    /// after a cancel sent for it (the stop), or otherwise.
    private enum StreamEnd { case refused, stopped, failed }

    private func streamFailed(_ g: Generation) -> StreamEnd {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        if !g.reported { return .refused }
        return g.cancelsSent > 0 ? .stopped : .failed
    }

    private func generationEnded(_ g: Generation) {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        g.running = false
        g.held = false
        g.previous = nil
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

    /// A blocking turn. It runs on MediaPipe's async call, as on Android, so a
    /// stop reaches it under the same hold rule as a streamed turn (the
    /// synchronous call has no generation a stop could be held for). Called
    /// off the main thread, after [beginGeneration] on it. The reply is the
    /// streamed chunks joined, as the streamed path delivers them; a stopped
    /// turn returns its text so far.
    @available(iOS 13.0.0, *)
    func generateResponse(generation g: Generation, prompt: String? = nil) throws -> String {
        let stream: AsyncThrowingStream<String, any Error>
        do {
            stream = try generateResponseAsync(generation: g, prompt: prompt)
        } catch {
            generationRefused(g)
            throw error
        }
        final class Reply: @unchecked Sendable {
            var text = ""
            var failure: (any Error)?
        }
        let reply = Reply()
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                for try await part in stream { reply.text += part }
            } catch {
                reply.failure = error
            }
            done.signal()
        }
        done.wait()
        if let failure = reply.failure { throw failure }
        return reply.text
    }

    @available(iOS 13.0.0, *)
    func generateResponseAsync(
        generation g: Generation,
        prompt: String? = nil
    ) throws -> AsyncThrowingStream<String, any Error> {
        if let prompt = prompt {
            try session.addQueryChunk(inputText: prompt)
        }

        // MediaPipe's stream starts its predict as it is built, so the
        // generation has started when this returns: the platform call is
        // answered only then. The outer stream sees each partial result, for
        // the held cancel above.
        let inner = session.generateResponseAsync()
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await partialResult in inner {
                        if !partialResult.isEmpty, self.generationReported(g) {
                            self.sendHeldCancel(for: g)
                        }
                        continuation.yield(partialResult)
                    }
                    self.generationEnded(g)
                    continuation.finish()
                } catch {
                    // MediaPipe's builder does not throw: a start it refuses
                    // (illegalMethodCall, "Response generation is already in
                    // progress. ...") arrives here, before any text. Such a generation never ran, so it
                    // gives the previous one back, as a refused start does.
                    // A stop ends MediaPipe's stream with an error too; it ends
                    // the turn as on Android, with the text so far.
                    switch self.streamFailed(g) {
                    case .refused:
                        self.generationRefused(g)
                        continuation.finish(throwing: error)
                    case .stopped:
                        #if DEBUG
                        print("[flutter_edge_ai_mediapipe] A stopped generation ended with: \(error)")
                        #endif
                        self.generationEnded(g)
                        continuation.finish()
                    case .failed:
                        self.generationEnded(g)
                        continuation.finish(throwing: error)
                    }
                }
            }
        }
    }

    // Access to session metrics
    var metrics: LlmInference.Session.Metrics {
        return session.metrics
    }
}
