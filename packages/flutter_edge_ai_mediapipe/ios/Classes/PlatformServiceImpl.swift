import Flutter
import UIKit

class PlatformServiceImpl : NSObject, PlatformService, FlutterStreamHandler {
    private var eventSink: FlutterEventSink?
    private var model: InferenceModel?
    private var session: InferenceSession?

    // Multi-session (.task): concurrently-open sessions keyed by sessionId.
    // The singleton `session` above stays the legacy path; these are the
    // openSession() sessions. Generation is serialized in Dart (a Mutex), so
    // at most one streams at a time — the shared event channel stays
    // unambiguous. Guarded by `sessionMapQueue` for thread-safe access.
    private var sessionMap: [Int64: InferenceSession] = [:]
    private let sessionMapQueue = DispatchQueue(label: "flutter_edge_ai.sessionMap")

    // 0.15.2: embedding migrated to the shared Dart-FFI + LiteRT path
    // (today: core's `CommonEmbeddingModel` over flutter_edge_ai_litertlm's
    // `lib/src/embedding/litert_embedding_pass.dart`). The pigeon
    // surface below is preserved for ABI continuity but no longer
    // backs the runtime path — Dart runs the embedder itself and never
    // calls these methods.

    /// The code Dart turns into a `ContextLimitException`, or `ERROR`.
    private static func code(of error: any Error) -> String {
        if case SessionError.contextLimit = error { return "CONTEXT_LIMIT" }
        return "ERROR"
    }

    /// [error] of a platform call: Pigeon passes only a [PigeonError] on with
    /// its own code and message.
    private static func asTurnError(_ error: any Error) -> any Error {
        guard error is SessionError else { return error }
        return PigeonError(code: code(of: error), message: error.localizedDescription, details: nil)
    }

    func createModel(
        maxTokens: Int64,
        modelPath: String,
        loraRanks: [Int64]?,
        preferredBackend: PreferredBackend?,
        maxNumImages: Int64?,
        supportAudio: Bool?,
        completion: @escaping (Result<Void, any Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                self.model = try InferenceModel(
                    modelPath: modelPath,
                    maxTokens: Int(maxTokens),
                    supportedLoraRanks: loraRanks?.map(Int.init),
                    maxNumImages: Int(maxNumImages ?? 0),
                    preferredBackend: preferredBackend,
                    supportAudio: supportAudio ?? false
                )
                DispatchQueue.main.async {
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func closeModel(completion: @escaping (Result<Void, any Error>) -> Void) {
        var closing = model
        session?.close()
        session = nil
        sessionMapQueue.sync {
            sessionMap.values.forEach { $0.close() }
            sessionMap.removeAll()
        }
        model = nil
        guard let lane = closing?.lane else {
            completion(.success(()))
            return
        }
        // The engine goes with its last session, after a turn that still runs,
        // and both off the main thread: the next model is not loaded beside it.
        lane.afterLastSession {
            closing = nil
            DispatchQueue.main.async { completion(.success(())) }
        }
    }

    /// A session made while its model was closed is dropped: kept, it would
    /// hold the engine, and [closeModel] waits for the last session.
    private func isOpen(_ model: InferenceModel) -> Bool {
        self.model?.lane === model.lane
    }

    private static let modelClosed = PigeonError(
        code: "Inference model closed", message: nil, details: nil)

    func createSession(
        temperature: Double,
        randomSeed: Int64,
        topK: Int64,
        topP: Double?,
        loraPath: String?,
        enableVisionModality: Bool?,
        enableAudioModality: Bool?,
        systemInstruction: String?,
        enableThinking: Bool?,
        completion: @escaping (Result<Void, any Error>) -> Void
    ) {
        guard let model = model else {
            completion(.failure(PigeonError(code: "Inference model not created", message: nil, details: nil)))
            return
        }

        if enableThinking == true {
            print("[FlutterEdgeAi] Warning: enableThinking=true is not supported on iOS (MediaPipe). " +
                  "Use Android or Desktop with .litertlm models for Gemma 4 thinking mode.")
        }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let newSession = try InferenceSession(
                    model: model,
                    temperature: Float(temperature),
                    randomSeed: Int(randomSeed),
                    topk: Int(topK),
                    topP: topP,
                    loraPath: loraPath,
                    enableVisionModality: enableVisionModality ?? false,
                    enableAudioModality: enableAudioModality ?? false
                )
                DispatchQueue.main.async {
                    guard self.isOpen(model) else {
                        completion(.failure(Self.modelClosed))
                        return
                    }
                    self.session?.close()
                    self.session = newSession
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func closeSession(completion: @escaping (Result<Void, any Error>) -> Void) {
        session?.close()
        session = nil
        completion(.success(()))
    }

    func sizeInTokens(prompt: String, completion: @escaping (Result<Int64, any Error>) -> Void) {
        guard let session = session else {
            completion(.failure(PigeonError(code: "Session not created", message: nil, details: nil)))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let tokenCount = try session.sizeInTokens(prompt: prompt)
                DispatchQueue.main.async { completion(.success(Int64(tokenCount))) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func addQueryChunk(prompt: String, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = session else {
            completion(.failure(PigeonError(code: "Session not created", message: nil, details: nil)))
            return
        }

        session.addQueryChunk(prompt: prompt)
        completion(.success(()))
    }

    // Add method for adding image
    func addImage(imageBytes: FlutterStandardTypedData, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = session else {
            completion(.failure(PigeonError(code: "Session not created", message: nil, details: nil)))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            guard let uiImage = UIImage(data: imageBytes.data) else {
                DispatchQueue.main.async {
                    completion(.failure(PigeonError(code: "Invalid image data", message: "Could not create UIImage from data", details: nil)))
                }
                return
            }

            guard let cgImage = uiImage.cgImage else {
                DispatchQueue.main.async {
                    completion(.failure(PigeonError(code: "Invalid image format", message: "Could not get CGImage from UIImage", details: nil)))
                }
                return
            }

            session.addImage(image: cgImage)

            DispatchQueue.main.async {
                completion(.success(()))
            }
        }
    }

    // Add audio input (supported since MediaPipe 0.10.33)
    func addAudio(audioBytes: FlutterStandardTypedData, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = session else {
            completion(.failure(PigeonError(code: "Session not created", message: nil, details: nil)))
            return
        }

        session.addAudio(audio: audioBytes.data)
        completion(.success(()))
    }

    func generateResponse(completion: @escaping (Result<String, any Error>) -> Void) {
        guard let session = session else {
            completion(.failure(PigeonError(code: "Session not created", message: nil, details: nil)))
            return
        }

        // Marked on main, where the stops arrive, before the start leaves it.
        let generation = session.beginGeneration()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let response = try session.generateResponse(generation: generation)
                DispatchQueue.main.async { completion(.success(response)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(Self.asTurnError(error))) }
            }
        }
    }

    /// The single-session lane's events carry no session id: a closed session's
    /// late text or end would land in the turn of the session after it.
    private func isCurrent(_ session: InferenceSession) -> Bool {
        self.session === session
    }

    @available(iOS 13.0, *)
    func generateResponseAsync(completion: @escaping (Result<Void, any Error>) -> Void) {
        print("[PLUGIN LOG] generateResponseAsync called")
        guard let session = session, let eventSink = eventSink else {
            print("[PLUGIN LOG] Session or eventSink not created")
            completion(.failure(PigeonError(code: "Session or eventSink not created", message: nil, details: nil)))
            return
        }

        print("[PLUGIN LOG] Session and eventSink available, starting generation")
        // Marked on main, where the stops arrive, before the start leaves it.
        let generation = session.beginGeneration()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                print("[PLUGIN LOG] Getting async stream from session")
                let stream = try session.generateResponseAsync(generation: generation)
                print("[PLUGIN LOG] Got stream, starting Task")
                Task.detached { [weak self] in
                    guard let self = self else {
                        print("[PLUGIN LOG] Self is nil in Task")
                        return
                    }
                    do {
                        print("[PLUGIN LOG] Starting to iterate over stream")
                        var tokenCount = 0
                        for try await token in stream {
                            tokenCount += 1
                            print("[PLUGIN LOG] Got token #\(tokenCount): '\(token)'")
                            DispatchQueue.main.async {
                                guard self.isCurrent(session) else { return }
                                print("[PLUGIN LOG] Sending token to Flutter via eventSink")
                                eventSink(["partialResult": token, "done": false])
                                print("[PLUGIN LOG] Token sent to Flutter")
                            }
                        }
                        print("[PLUGIN LOG] Stream finished after \(tokenCount) tokens")
                        DispatchQueue.main.async {
                            guard self.isCurrent(session) else { return }
                            print("[PLUGIN LOG] Sending FlutterEndOfEventStream")
                            eventSink(FlutterEndOfEventStream)
                            print("[PLUGIN LOG] FlutterEndOfEventStream sent")
                        }
                    } catch {
                        print("[PLUGIN LOG] Error in stream iteration: \(error)")
                        DispatchQueue.main.async {
                            guard self.isCurrent(session) else { return }
                            eventSink(FlutterError(code: Self.code(of: error), message: error.localizedDescription, details: nil))
                            // The turn is over either way (a cancelled
                            // generation ends here too): without the end, the
                            // Dart stream waits for it forever.
                            eventSink(FlutterEndOfEventStream)
                        }
                    }
                }
                DispatchQueue.main.async {
                    print("[PLUGIN LOG] Completing with success")
                    completion(.success(()))
                }
            } catch {
                print("[PLUGIN LOG] Error creating stream: \(error)")
                session.generationRefused(generation)
                DispatchQueue.main.async {
                    completion(.failure(Self.asTurnError(error)))
                }
            }
        }
    }

    func stopGeneration(completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = session else {
            completion(.failure(PigeonError(code: "Session not created", message: nil, details: nil)))
            return
        }

        do {
            try session.cancelGeneration()
            completion(.success(()))
        } catch {
            completion(.failure(error))
        }
    }

    // MARK: - Multi-session (.task) — session-scoped twins keyed by sessionId.
    // The legacy singleton methods above are untouched; these address one of N
    // concurrently-open sessions held in `sessionMap`.

    private func requireSession(_ sessionId: Int64) -> InferenceSession? {
        sessionMapQueue.sync { sessionMap[sessionId] }
    }

    func createSessionForId(
        sessionId: Int64,
        temperature: Double,
        randomSeed: Int64,
        topK: Int64,
        topP: Double?,
        loraPath: String?,
        enableVisionModality: Bool?,
        enableAudioModality: Bool?,
        systemInstruction: String?,
        enableThinking: Bool?,
        completion: @escaping (Result<Void, any Error>) -> Void
    ) {
        guard let model = model else {
            completion(.failure(PigeonError(code: "Inference model not created", message: nil, details: nil)))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let newSession = try InferenceSession(
                    model: model,
                    temperature: Float(temperature),
                    randomSeed: Int(randomSeed),
                    topk: Int(topK),
                    topP: topP,
                    loraPath: loraPath,
                    enableVisionModality: enableVisionModality ?? false,
                    enableAudioModality: enableAudioModality ?? false
                )
                DispatchQueue.main.async {
                    guard self.isOpen(model) else {
                        completion(.failure(Self.modelClosed))
                        return
                    }
                    self.sessionMapQueue.sync {
                        try? self.sessionMap[sessionId]?.cancelGeneration()
                        self.sessionMap[sessionId]?.close()
                        self.sessionMap[sessionId] = newSession
                    }
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func closeSessionId(sessionId: Int64, completion: @escaping (Result<Void, any Error>) -> Void) {
        sessionMapQueue.sync { sessionMap.removeValue(forKey: sessionId)?.close() }
        completion(.success(()))
    }

    func sizeInTokensForSession(sessionId: Int64, prompt: String, completion: @escaping (Result<Int64, any Error>) -> Void) {
        guard let session = requireSession(sessionId) else {
            completion(.failure(PigeonError(code: "Session \(sessionId) not found", message: nil, details: nil)))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let n = try session.sizeInTokens(prompt: prompt)
                DispatchQueue.main.async { completion(.success(Int64(n))) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func addQueryChunkToSession(sessionId: Int64, prompt: String, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = requireSession(sessionId) else {
            completion(.failure(PigeonError(code: "Session \(sessionId) not found", message: nil, details: nil)))
            return
        }
        session.addQueryChunk(prompt: prompt)
        completion(.success(()))
    }

    func addImageToSession(sessionId: Int64, imageBytes: FlutterStandardTypedData, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = requireSession(sessionId) else {
            completion(.failure(PigeonError(code: "Session \(sessionId) not found", message: nil, details: nil)))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let uiImage = UIImage(data: imageBytes.data), let cgImage = uiImage.cgImage else {
                DispatchQueue.main.async {
                    completion(.failure(PigeonError(code: "Invalid image data", message: nil, details: nil)))
                }
                return
            }
            session.addImage(image: cgImage)
            DispatchQueue.main.async { completion(.success(())) }
        }
    }

    func addAudioToSession(sessionId: Int64, audioBytes: FlutterStandardTypedData, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = requireSession(sessionId) else {
            completion(.failure(PigeonError(code: "Session \(sessionId) not found", message: nil, details: nil)))
            return
        }
        session.addAudio(audio: audioBytes.data)
        completion(.success(()))
    }

    func generateResponseForSession(sessionId: Int64, completion: @escaping (Result<String, any Error>) -> Void) {
        guard let session = requireSession(sessionId) else {
            completion(.failure(PigeonError(code: "Session \(sessionId) not found", message: nil, details: nil)))
            return
        }
        // Marked on main, where the stops arrive, before the start leaves it.
        let generation = session.beginGeneration()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let response = try session.generateResponse(generation: generation)
                DispatchQueue.main.async { completion(.success(response)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(Self.asTurnError(error))) }
            }
        }
    }

    @available(iOS 13.0, *)
    func generateResponseAsyncForSession(sessionId: Int64, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = requireSession(sessionId), let eventSink = eventSink else {
            completion(.failure(PigeonError(code: "Session \(sessionId) or eventSink not available", message: nil, details: nil)))
            return
        }
        // Marked on main, where the stops arrive, before the start leaves it.
        let generation = session.beginGeneration()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let stream = try session.generateResponseAsync(generation: generation)
                Task.detached {
                    do {
                        for try await token in stream {
                            DispatchQueue.main.async {
                                eventSink(["partialResult": token, "done": false, "sessionId": sessionId])
                            }
                        }
                        // Tagged completion — NOT FlutterEndOfEventStream (which
                        // would close the channel for every other session).
                        DispatchQueue.main.async {
                            eventSink(["partialResult": "", "done": true, "sessionId": sessionId])
                        }
                    } catch {
                        // Surface as a TAGGED DATA event (not FlutterError,
                        // which the EventChannel broadcasts to every session's
                        // listener and from which Dart can't route by id). Dart
                        // demuxes {code, sessionId} and closes only this
                        // session, releasing its generation mutex.
                        DispatchQueue.main.async {
                            eventSink(["code": Self.code(of: error), "message": error.localizedDescription, "sessionId": sessionId])
                        }
                    }
                }
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                session.generationRefused(generation)
                DispatchQueue.main.async { completion(.failure(Self.asTurnError(error))) }
            }
        }
    }

    func stopGenerationForSession(sessionId: Int64, completion: @escaping (Result<Void, any Error>) -> Void) {
        guard let session = requireSession(sessionId) else {
            completion(.failure(PigeonError(code: "Session \(sessionId) not found", message: nil, details: nil)))
            return
        }
        do {
            try session.cancelGeneration()
            completion(.success(()))
        } catch {
            completion(.failure(error))
        }
    }

    // 0.15.2: embedding pigeon methods dropped from PlatformService.
    // Dart talks to LiteRT C API directly via dart:ffi
    // (flutter_edge_ai_litertlm's lib/src/embedding/litert_embedding_pass.dart).

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        self.eventSink = nil
        return nil
    }
}
