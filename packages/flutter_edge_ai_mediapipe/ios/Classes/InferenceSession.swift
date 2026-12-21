import CoreGraphics
import Foundation

/// What a turn needs of MediaPipe's `LlmInference.Session`. This file does not
/// import MediaPipe, so its rules run on a Mac against a fake.
protocol NativeSession: AnyObject {
    func add(text: String) throws
    func add(image: CGImage) throws
    func add(audio: Data) throws
    func generateResponseAsync() -> AsyncThrowingStream<String, any Error>
    func cancelGenerateResponseAsync() throws
    func sizeInTokens(text: String) throws -> Int
    /// Waits for the input added so far to be processed, and throws when the
    /// graph refused it.
    func cloned() throws -> any NativeSession
}

enum SessionError: LocalizedError {
    /// A session of this engine is generating.
    case engineBusy
    /// The input did not fit the context window; the session is as it was
    /// before the turn.
    case contextLimit(String)

    var errorDescription: String? {
        switch self {
        case .engineBusy:
            return "Response generation is already in progress on a session of this model."
        case .contextLimit(let message):
            return message
        }
    }

    /// [error] as a turn reports it: a refused input is a context limit, and
    /// anything else stays what it is.
    static func ofTurn(_ error: any Error) -> any Error {
        let text = "\(error)"
        guard text.contains("OUT_OF_RANGE") || text.contains("Input is too long") else {
            return error
        }
        // MediaPipe's line with the numbers, without its source trace.
        let message = error.localizedDescription
        let line = message.range(of: "Input is too long").map {
            message[$0.lowerBound...].prefix { !$0.isNewline }
        }
        return SessionError.contextLimit(
            line.map(String.init) ?? "The input did not fit the context window")
    }
}

/// What the sessions of one engine share: one generation at a time, and the
/// thread native sessions are deleted on. MediaPipe deletes a session in its
/// `deinit`, which waits for the graph, so it runs here, off the main thread,
/// and not while a generation runs.
final class EngineLane {
    private let queue = DispatchQueue(
        label: "flutter_edge_ai_mediapipe.engine", qos: .userInitiated)
    // Both are touched on [queue] only.
    private var generating = false
    private var retired: [AnyObject] = []

    /// Takes the engine for one turn, or returns false while another has it.
    /// Never waits for that turn. Not for the main thread.
    func claim() -> Bool {
        queue.sync {
            if generating { return false }
            generating = true
            return true
        }
    }

    func release() {
        queue.sync {
            generating = false
            retired.removeAll()
        }
    }

    /// Deletes a session no one uses any more. It arrives as the one reference
    /// left, so the delete cannot happen on the caller's thread.
    fileprivate func retire(_ last: Unmanaged<AnyObject>) {
        queue.async {
            let session = last.takeRetainedValue()
            if self.generating { self.retired.append(session) }
        }
    }

    /// Runs [work] after the deletes asked for so far.
    func afterRetired(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }
}

/// Owns a native session: whoever drops it last, the lane deletes it.
private final class HeldSession {
    private var session: (any NativeSession)?
    private let lane: EngineLane

    init(_ session: any NativeSession, lane: EngineLane) {
        self.session = session
        self.lane = lane
    }

    var native: any NativeSession { session.unsafelyUnwrapped }

    deinit {
        let last = Unmanaged.passRetained(native as AnyObject)
        session = nil
        lane.retire(last)
    }
}

/// A conversation with the model.
///
/// MediaPipe kills a session whose input the context window refuses, and does
/// not report it in one way: the start throws `OUT_OF_RANGE`, or the turn ends
/// with no text and no error (#882). A start that throws also leaves the
/// engine locked for good: MediaPipe marks the generation as running and
/// clears the mark only when it completes. And a session whose reply filled
/// the window never calls back on its next generation.
///
/// So a turn runs on a clone of [session], and the clone takes its place once
/// the turn has worked. The turn's inputs are kept here and added to the clone
/// when it starts: a clone taken at the first input could meet another
/// session's generation. A second clone, taken before the generation is asked
/// for, waits for the prefill and says whether the window took the input. A
/// refused turn leaves [session] as it was, with its history.
final class InferenceSession {
    private enum Input {
        case text(String)
        case image(CGImage)
        case audio(Data)
    }

    private let lane: EngineLane
    /// Guards [session] and [inputs].
    private let stateLock = NSLock()
    private var session: HeldSession
    /// The next turn's inputs, in order.
    private var inputs: [Input] = []

    init(native: any NativeSession, lane: EngineLane) {
        self.lane = lane
        self.session = HeldSession(native, lane: lane)
    }

    private func withState<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    func sizeInTokens(prompt: String) throws -> Int {
        let current = withState { session }
        return try current.native.sizeInTokens(text: prompt)
    }

    func addQueryChunk(prompt: String) {
        withState { inputs.append(.text(prompt)) }
    }

    func addImage(image: CGImage) {
        withState { inputs.append(.image(image)) }
    }

    func addAudio(audio: Data) {
        withState { inputs.append(.audio(audio)) }
    }

    // MediaPipe aborts the process ("Check failed:
    // !rolled_back_token_id.empty()", at the next decode) when a cancel reaches
    // a generation within milliseconds of its start, as measured on Android,
    // whose executor is the same C++. So a cancel asked for while a generation
    // runs but has reported no text yet is held and sent with its first text;
    // a generation that ends first needs none. A prefill cannot be interrupted
    // anyway, so the stop still takes effect at the first decode step. A
    // cancel after the first text is sent at once; one with no generation
    // running is dropped: it stops nothing. Each generation keeps its own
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
        /// The native session it runs on, from its start to its end.
        fileprivate var session: HeldSession?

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
        g.session = nil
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
        cancelLock.lock()
        let running = g.session
        cancelLock.unlock()
        do {
            try running?.native.cancelGenerateResponseAsync()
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

    /// How [g]'s turn failed: before any text (an input or a start MediaPipe
    /// refused), after a cancel sent for it (the stop), or otherwise.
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
        g.session = nil
        g.previous = nil
    }

    private func generationStarts(_ g: Generation, on session: HeldSession) {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        g.session = session
    }

    private func hasReported(_ g: Generation) -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return g.reported
    }

    /// A blocking turn. It runs on MediaPipe's async call, as on Android, so a
    /// stop reaches it under the same hold rule as a streamed turn (the
    /// synchronous call has no generation a stop could be held for). Called
    /// off the main thread, after [beginGeneration] on it. The reply is the
    /// streamed chunks joined, as the streamed path delivers them; a stopped
    /// turn returns its text so far.
    func generateResponse(generation g: Generation) throws -> String {
        let stream: AsyncThrowingStream<String, any Error>
        do {
            stream = try generateResponseAsync(generation: g)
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

    /// Starts a turn on the inputs added so far. Throws while another
    /// generation of the engine runs, or when the session cannot be cloned;
    /// the inputs are then still here for the next start. Everything later,
    /// a refused input included, ends the stream. Not for the main thread.
    func generateResponseAsync(
        generation g: Generation
    ) throws -> AsyncThrowingStream<String, any Error> {
        guard lane.claim() else { throw SessionError.engineBusy }
        let turn: HeldSession
        do {
            let current = withState { session }
            turn = HeldSession(try current.native.cloned(), lane: lane)
        } catch {
            lane.release()
            Self.warn("the session could not be cloned for a turn: \(error)")
            throw error
        }
        let taken = withState { () -> [Input] in
            defer { inputs = [] }
            return inputs
        }
        return AsyncThrowingStream { continuation in
            Task {
                let failure = await self.run(g, on: turn, inputs: taken) {
                    continuation.yield($0)
                }
                // The engine is free before the end is reported: the next
                // turn can start on it.
                self.lane.release()
                continuation.finish(throwing: failure)
            }
        }
    }

    /// Runs [g] on [turn] and returns how it failed, or nil. Keeps [turn] as
    /// the session unless the turn failed before any text.
    private func run(
        _ g: Generation,
        on turn: HeldSession,
        inputs: [Input],
        onText: (String) -> Void
    ) async -> (any Error)? {
        do {
            try await Self.offPool {
                for input in inputs {
                    switch input {
                    case .text(let text): try turn.native.add(text: text)
                    case .image(let image): try turn.native.add(image: image)
                    case .audio(let audio): try turn.native.add(audio: audio)
                    }
                }
                _ = try turn.native.cloned()
            }
            generationStarts(g, on: turn)
            for try await part in turn.native.generateResponseAsync() {
                if !part.isEmpty, generationReported(g) {
                    sendHeldCancel(for: g)
                }
                onText(part)
            }
            if !hasReported(g) {
                // MediaPipe ends a dead session's turn without an error too.
                try await Self.offPool { _ = try turn.native.cloned() }
            }
            generationEnded(g)
            withState { session = turn }
            return nil
        } catch {
            switch streamFailed(g) {
            case .refused:
                // Such a generation never ran, so it gives the previous one
                // back, as a refused start does.
                generationRefused(g)
                let failure = SessionError.ofTurn(error)
                if !(failure is SessionError) {
                    Self.warn("a turn failed before any text: \(error)")
                }
                return failure
            case .stopped:
                // A stop ends MediaPipe's stream with an error too; it ends
                // the turn as on Android, with the text so far.
                #if DEBUG
                print("[flutter_edge_ai_mediapipe] A stopped generation ended with: \(error)")
                #endif
                generationEnded(g)
                withState { session = turn }
                return nil
            case .failed:
                generationEnded(g)
                withState { session = turn }
                return error
            }
        }
    }

    /// Runs [work], which can wait for a whole prefill, off Swift's own
    /// threads.
    private static func offPool(_ work: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(with: Result(catching: work))
            }
        }
    }

    private static func warn(_ message: String) {
        print("[flutter_edge_ai_mediapipe] WARNING: \(message)")
    }
}
