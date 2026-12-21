// Host tests of Classes/InferenceSession.swift, which does not import
// MediaPipe: the rules of a turn, against a fake native session. They say
// nothing about MediaPipe itself; the example's mediapipe_* integration tests
// do that on a device.
//
// Run from packages/flutter_edge_ai_mediapipe/ios (a Mac, no simulator):
//   swiftc -swift-version 5 -parse-as-library Classes/InferenceSession.swift \
//     Tests/inference_session_test.swift -o /tmp/ist && /tmp/ist
import CoreGraphics
import Foundation

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

let overflowText = "OUT_OF_RANGE: Graph has errors: \nCalculator failed: "
    + "Input is too long for the model to process: 63 + 634.\n=== trace"

/// What the fakes of one engine share.
final class Engine {
    let lock = NSLock()
    var generating = 0
    var starts = 0
    var overlapped = false
    var deletedOnMain = 0
    var deletedWhileGenerating = 0
    var deleted = 0
    func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
}

final class Fake: NativeSession {
    enum Reply {
        case text([String]), silent, failing([String], String)
        /// Ends when [finish] is called.
        case open
    }

    let engine: Engine
    var history: [String]
    var reply: Reply = .text(["ok"])
    /// Errors by call.
    var addError: String?, cloneError: String?, cancelError: String?, sizeError: String?
    /// Set on the session a clone gives.
    var onClone: ((Fake) -> Void)?
    /// The clone fails like this once the session has generated.
    var deadAfterReply: String?
    /// The clone waits for this, as MediaPipe's does for the prefill.
    var cloneGate: DispatchSemaphore?
    var cloning = false
    var onCancel: (() -> Void)?
    var cancels = 0
    var continuation: AsyncThrowingStream<String, any Error>.Continuation?

    init(_ engine: Engine, history: [String] = []) {
        self.engine = engine
        self.history = history
    }

    deinit {
        let main = Thread.isMainThread
        engine.sync {
            engine.deleted += 1
            if main { engine.deletedOnMain += 1 }
            if engine.generating > 0 { engine.deletedWhileGenerating += 1 }
        }
    }

    func add(text: String) throws {
        if let addError { throw Failure(addError) }
        history.append(text)
    }
    func add(image: CGImage) throws { history.append("<image>") }
    func add(audio: Data) throws { history.append("<audio>") }

    func generateResponseAsync() -> AsyncThrowingStream<String, any Error> {
        engine.sync {
            engine.starts += 1
            if engine.generating > 0 { engine.overlapped = true }
            engine.generating += 1
        }
        cloneError = deadAfterReply
        return AsyncThrowingStream { c in
            continuation = c
            switch reply {
            case .text(let parts):
                parts.forEach { c.yield($0) }
                history.append("=" + parts.joined())
                finish()
            case .silent: finish()
            case .failing(let parts, let error):
                parts.forEach { c.yield($0) }
                finish(Failure(error))
            case .open: break
            }
        }
    }

    func say(_ text: String) { continuation?.yield(text) }

    func finish(_ error: (any Error)? = nil) {
        engine.sync { engine.generating -= 1 }
        continuation?.finish(throwing: error)
    }

    func cancelGenerateResponseAsync() throws {
        cancels += 1
        onCancel?()
        if let cancelError { throw Failure(cancelError) }
    }

    func sizeInTokens(text: String) throws -> Int {
        if let sizeError { throw Failure(sizeError) }
        return history.count
    }

    func cloned() throws -> any NativeSession {
        if let cloneGate {
            cloning = true
            cloneGate.wait()
        }
        if let cloneError { throw Failure(cloneError) }
        let copy = Fake(engine, history: history)
        copy.onClone = onClone
        onClone?(copy)
        return copy
    }
}

extension InferenceSession {
    convenience init(native: Fake, lane: EngineLane) {
        // A fake counts tokens, so it is taken at once.
        try! self.init(lane: lane) { native }
    }
}

/// A session over a fake; [turns] are the clones it took, checks included.
final class Rig {
    let engine: Engine
    let lane: EngineLane
    private(set) var native: Fake!
    var session: InferenceSession!
    /// Prepares each clone; reset it to change the next turn.
    var prepare: (Fake) -> Void = { _ in }
    /// Strong, or a turn's clone is gone before the test can drive it.
    var clones: [Fake] = []
    var keep = false

    init(engine: Engine = Engine(), lane: EngineLane = EngineLane()) {
        self.engine = engine
        self.lane = lane
        let fake = Fake(engine)
        fake.onClone = { [weak self] copy in
            guard let self else { return }
            self.prepare(copy)
            if self.keep { self.clones.append(copy) }
        }
        session = InferenceSession(native: fake, lane: lane)
    }

    /// One blocking turn: its text, or its error.
    func turn(_ input: String? = nil) -> Result<String, any Error> {
        if let input { session.addQueryChunk(prompt: input) }
        let g = session.beginGeneration()
        return Result { try session.generateResponse(generation: g) }
    }

    /// What the session holds, as the next turn's clone sees it.
    func held() -> [String] {
        let was = prepare
        var seen: [String] = []
        prepare = { copy in if seen.isEmpty { seen = copy.history }; copy.reply = .silent }
        _ = turn()
        prepare = was
        return seen
    }
}

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1; print("FAILED line \(line): \(what)") }
}

func isLimit(_ r: Result<String, any Error>) -> Bool {
    if case .failure(SessionError.contextLimit) = r { return true }
    return false
}
func isBusy(_ error: (any Error)?) -> Bool {
    if case SessionError.engineBusy? = error { return true }
    return false
}
func text(_ r: Result<String, any Error>) -> String? { try? r.get() }
func message(_ r: Result<String, any Error>) -> String? {
    if case .failure(let e) = r { return e.localizedDescription }
    return nil
}

/// Waits for what another thread does.
func eventually(_ body: () -> Bool) -> Bool {
    for _ in 0..<500 {
        if body() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return false
}

/// Runs what is queued on the main thread, where the tests run too, until
/// [body] is true.
func onMain(until body: () -> Bool) -> Bool {
    let end = Date() + 5
    while !body() {
        if Date() > end { return false }
        RunLoop.main.run(until: Date() + 0.005)
    }
    return true
}

/// A streamed turn, driven by hand.
final class Streamed {
    let g: InferenceSession.Generation
    var error: (any Error)?
    var text = ""
    let ended = DispatchSemaphore(value: 0)
    init(_ s: InferenceSession) {
        g = s.beginGeneration()
        start(s)
    }
    private func start(_ s: InferenceSession) {
        do {
            let stream = try s.generateResponseAsync(generation: g)
            Task {
                do { for try await p in stream { self.text += p } } catch { self.error = error }
                self.ended.signal()
            }
        } catch {
            s.generationRefused(g)
            self.error = error
            ended.signal()
        }
    }
    func wait() -> Bool { ended.wait(timeout: .now() + 5) == .success }
}

let tests: [(String, () throws -> Void)] = [
    ("a turn that worked is kept, inputs in order", {
        let r = Rig()
        r.session.addAudio(audio: Data())
        check(text(r.turn("q1")) == "ok", "reply")
        check(text(r.turn("q2")) == "ok", "second reply")
        check(r.held() == ["<audio>", "q1", "=ok", "q2", "=ok"], "history")
    }),
    ("an input the check refuses never starts a generation", {
        let r = Rig()
        _ = r.turn("q1")
        let starts = r.engine.starts
        r.prepare = { $0.cloneError = $0.history.contains("long") ? nil : overflowText }
        let refused = r.turn("long")
        check(isLimit(refused), "context limit, got \(refused)")
        check(message(refused) == "Input is too long for the model to process: 63 + 634.",
              "message \(message(refused) ?? "nil")")
        check(r.engine.starts == starts, "a start that throws locks MediaPipe's engine")
        r.prepare = { _ in }
        check(text(r.turn("q2")) == "ok", "the session still works")
        check(r.held() == ["q1", "=ok", "q2", "=ok"], "the refused input is gone")
    }),
    ("an overflow thrown by the input is a context limit", {
        let r = Rig()
        r.prepare = { $0.addError = overflowText }
        check(isLimit(r.turn("long")), "context limit")
        r.prepare = { _ in }
        check(r.held() == [], "history")
    }),
    ("an overflow thrown by the start is a context limit", {
        let r = Rig()
        _ = r.turn("q1")
        r.prepare = { $0.reply = .failing([], overflowText) }
        check(isLimit(r.turn("long")), "context limit")
        check(r.held() == ["q1", "=ok"], "history")
    }),
    ("a turn without text on a session that died of the window", {
        let r = Rig()
        _ = r.turn("q1")
        r.prepare = { $0.reply = .silent; $0.deadAfterReply = overflowText }
        check(isLimit(r.turn("q2")), "context limit")
        check(r.held() == ["q1", "=ok"], "history")
    }),
    ("a turn without text on a session that died otherwise is an error", {
        let r = Rig()
        _ = r.turn("q1")
        r.prepare = { $0.reply = .silent; $0.deadAfterReply = "Graph has errors" }
        check(message(r.turn("q2")) == "Graph has errors", "its own error")
        check(r.held() == ["q1", "=ok"], "history")
    }),
    ("a turn without text on a live session is an empty reply", {
        let r = Rig()
        r.prepare = { $0.reply = .silent }
        check(text(r.turn("q1")) == "", "empty reply")
        check(r.held() == ["q1"], "kept")
    }),
    ("a session that cannot be cloned fails the turn and keeps its inputs", {
        let r = Rig()
        let fake = Fake(r.engine)
        fake.cloneError = "not today"
        r.session = InferenceSession(native: fake, lane: r.lane)
        check(message(r.turn("q1")) == "not today", "its own error")
        fake.cloneError = nil
        check(text(r.turn()) == "ok", "the engine is free again")
        check(try r.session.sizeInTokens(prompt: "") == 2, "q1 and its reply")
    }),
    ("a start during another session's generation is refused, inputs kept", {
        let a = Rig(), b = Rig(engine: a.engine, lane: a.lane)
        a.keep = true
        a.prepare = { $0.reply = .open }
        a.session.addQueryChunk(prompt: "a1")
        let one = Streamed(a.session)
        check(eventually { a.engine.sync { a.engine.generating } == 1 }, "a runs")
        check({ if case .failure(let e) = b.turn("b1") { return isBusy(e) }; return false }(), "busy")
        a.session.addQueryChunk(prompt: "a2")
        a.clones[0].say("hi")
        a.clones[0].finish()
        check(one.wait() && one.text == "hi", "a ends")
        check(text(b.turn()) == "ok", "b runs, with no wait")
        check(b.held() == ["b1", "=ok"], "b's input was kept")
        a.prepare = { _ in }
        _ = a.turn()
        check(a.held() == ["a1", "a2", "=ok"], "an input added meanwhile is the next turn's")
        check(!a.engine.overlapped, "generations overlapped")
    }),
    ("a stop before the first text is sent with it, to the running clone", {
        let r = Rig()
        r.keep = true
        r.prepare = { $0.reply = .open }
        r.session.addQueryChunk(prompt: "q1")
        let turn = Streamed(r.session)
        try r.session.cancelGeneration()
        check(eventually { r.engine.sync { r.engine.generating } == 1 }, "runs")
        check(r.clones.allSatisfy { $0.cancels == 0 }, "held")
        r.clones[0].say("hi")
        check(eventually { r.clones[0].cancels == 1 }, "sent with the first text")
        // MediaPipe ends a stopped stream with an error.
        r.clones[0].finish(Failure("cancelled"))
        check(turn.wait() && turn.error == nil && turn.text == "hi", "a stop is no error")
        r.prepare = { _ in }
        check(r.held() == ["q1"], "the stopped turn is kept")
    }),
    ("a stop held for a refused start goes back to the generation that runs", {
        let r = Rig()
        r.keep = true
        r.prepare = { $0.reply = .open }
        let one = Streamed(r.session)
        check(eventually { r.engine.sync { r.engine.generating } == 1 }, "runs")
        let g = r.session.beginGeneration()
        try r.session.cancelGeneration()
        do {
            _ = try r.session.generateResponseAsync(generation: g)
            check(false, "the second start was taken")
        } catch {
            r.session.generationRefused(g)
            check(isBusy(error), "busy")
        }
        r.clones[0].say("hi")
        check(eventually { r.clones[0].cancels == 1 }, "the stop was lost")
        r.clones[0].finish()
        check(one.wait(), "ends")
        try r.session.cancelGeneration()
        check(r.clones.map(\.cancels).reduce(0, +) == 1, "an idle stop is not sent")
    }),
    ("a turn that fails after its text is an error, not a stop", {
        let r = Rig()
        r.prepare = { $0.reply = .failing(["par"], "boom") }
        check(message(r.turn("q1")) == "boom", "error")
        r.prepare = { _ in }
        check(text(r.turn("q2")) == "ok", "the engine is free")
    }),
    ("a cancel that failed does not turn a later error into a stop", {
        let r = Rig()
        r.keep = true
        r.prepare = { $0.reply = .open; $0.cancelError = "no" }
        let turn = Streamed(r.session)
        check(eventually { r.engine.sync { r.engine.generating } == 1 }, "runs")
        try r.session.cancelGeneration()
        r.clones[0].say("hi")
        check(eventually { r.clones[0].cancels == 1 }, "sent")
        Thread.sleep(forTimeInterval: 0.02)
        r.clones[0].finish(Failure("boom"))
        check(turn.wait() && turn.error?.localizedDescription == "boom", "error")
    }),
    ("sessions are deleted off the main thread, never while one generates", {
        let a = Rig(), engine = a.engine
        var b: Rig? = Rig(engine: engine, lane: a.lane)
        for i in 0..<20 { _ = b!.turn("q\(i)") }
        weak var running: Fake?
        a.prepare = { $0.reply = .open; running = running ?? $0 }
        let one = Streamed(a.session)
        check(eventually { engine.sync { engine.generating } == 1 }, "a runs")
        let before = engine.sync { engine.deleted }
        b = nil // on the main thread
        Thread.sleep(forTimeInterval: 0.05)
        check(engine.sync { engine.deleted } == before, "deleted during a generation")
        running?.finish()
        check(one.wait(), "a ends")
        // b's session, a's before the turn and the check after a turn with no text.
        check(eventually { engine.sync { engine.deleted } == before + 3 }, "deleted after it")
        check(engine.deletedOnMain == 0, "\(engine.deletedOnMain) on main")
        check(engine.deletedWhileGenerating == 0, "\(engine.deletedWhileGenerating) while generating")
    }),
    ("a stop during the prefill waits for the first text", {
        let r = Rig()
        r.keep = true
        let prefill = DispatchSemaphore(value: 0)
        r.prepare = { $0.reply = .open; if r.clones.isEmpty { $0.cloneGate = prefill } }
        let turn = Streamed(r.session)
        check(eventually { r.clones.first?.cloning == true }, "prefills")
        try r.session.cancelGeneration()
        check(r.engine.sync { r.engine.starts } == 0, "started before the prefill ended")
        check(r.clones[0].cancels == 0, "sent during the prefill")
        r.clones[0].cloneGate = nil
        prefill.signal()
        check(eventually { r.engine.sync { r.engine.generating } == 1 }, "runs")
        check(r.clones[0].cancels == 0, "sent before the first text")
        r.clones[0].say("hi")
        check(eventually { r.clones[0].cancels == 1 }, "sent with the first text")
        r.clones[0].finish(Failure("cancelled"))
        check(turn.wait() && turn.error == nil && turn.text == "hi", "a stop is no error")
        check(r.clones.map(\.cancels).reduce(0, +) == 1, "one cancel, to the turn's clone")
    }),
    ("a stop during a prefill that is then refused stops nothing", {
        let r = Rig()
        r.keep = true
        let prefill = DispatchSemaphore(value: 0)
        r.prepare = { $0.cloneError = overflowText; $0.cloneGate = prefill }
        let turn = Streamed(r.session)
        check(eventually { r.clones.first?.cloning == true }, "prefills")
        try r.session.cancelGeneration()
        prefill.signal()
        check(turn.wait(), "ends")
        check({ if case SessionError.contextLimit? = turn.error { return true }; return false }(),
              "context limit")
        check(r.engine.sync { r.engine.starts } == 0, "started")
        r.prepare = { _ in }
        check(text(r.turn("q2")) == "ok", "the next turn runs")
        check(r.clones.allSatisfy { $0.cancels == 0 }, "the stop reached a later turn")
    }),
    ("a turn waits for a closed session's turn", {
        let a = Rig(), b = Rig(engine: a.engine, lane: a.lane), c = Rig(engine: a.engine, lane: a.lane)
        a.keep = true
        let prefill = DispatchSemaphore(value: 0)
        a.prepare = { if a.clones.isEmpty { $0.reply = .open; $0.cloneGate = prefill } }
        let one = Streamed(a.session)
        check(eventually { a.clones.first?.cloning == true }, "a prefills")
        a.session.close()
        b.session.addQueryChunk(prompt: "b1")
        let two = Streamed(b.session)
        check(two.error == nil, "refused beside a closed session's turn")
        check({ if case .failure(let e) = c.turn() { return isBusy(e) }; return false }(),
              "a turn waited behind an open session's")
        a.clones[0].cloneGate = nil
        prefill.signal()
        check(eventually { a.engine.sync { a.engine.generating } == 1 }, "a runs")
        Thread.sleep(forTimeInterval: 0.02)
        check(a.engine.sync { a.engine.starts } == 1, "b did not wait")
        a.clones[0].finish()
        check(one.wait() && two.wait() && two.text == "ok", "b runs after a")
        check(b.held() == ["b1", "=ok"], "b's input")
        check(!a.engine.overlapped, "generations overlapped")
    }),
    ("the wait for a closed session's turn is bounded", {
        let a = Rig(lane: EngineLane(waitLimit: 0.05))
        let b = Rig(engine: a.engine, lane: a.lane)
        a.keep = true
        a.prepare = { $0.reply = .open }
        let one = Streamed(a.session)
        check(eventually { a.engine.sync { a.engine.generating } == 1 }, "a runs")
        a.session.close()
        _ = Rig(engine: a.engine, lane: a.lane) // to delete after a's turn
        let asked = Date()
        check({ if case .failure(let e) = b.turn("b1") { return isBusy(e) }; return false }(), "busy")
        check(Date().timeIntervalSince(asked) < 2, "waited past the limit")
        check(a.engine.sync { a.engine.deletedWhileGenerating } == 0, "deleted during a's turn")
        a.clones[0].finish()
        check(one.wait(), "a ends")
        check(text(b.turn()) == "ok", "the engine is free")
        check(b.held() == ["b1", "=ok"], "b's input was kept")
    }),
    ("a session closed while its turn waits does not run it", {
        let a = Rig(), b = Rig(engine: a.engine, lane: a.lane), c = Rig(engine: a.engine, lane: a.lane)
        a.keep = true
        a.prepare = { $0.reply = .open }
        let one = Streamed(a.session)
        check(eventually { a.engine.sync { a.engine.generating } == 1 }, "a runs")
        a.session.close()
        let two = Streamed(b.session)
        b.session.close()
        let three = Streamed(c.session)
        a.clones[0].finish()
        check(one.wait() && two.wait() && three.wait(), "all end")
        check({ if case SessionError.closed? = two.error { return true }; return false }(), "b is closed")
        check(three.text == "ok", "c runs")
        check(a.engine.sync { a.engine.starts } == 2, "b's turn ran")
        check(!a.engine.overlapped, "generations overlapped")
    }),
    ("the engine goes after the turn that runs and the last session", {
        let engine = Engine(), lane = EngineLane()
        var a: Rig? = Rig(engine: engine, lane: lane)
        var b: Rig? = Rig(engine: engine, lane: lane)
        weak var running: Fake?
        let prefill = DispatchSemaphore(value: 0)
        a!.prepare = {
            guard running == nil else { return }
            $0.reply = .open
            $0.cloneGate = prefill
            running = $0
        }
        let one = Streamed(a!.session)
        check(eventually { running?.cloning == true }, "a prefills")
        a!.session.close()
        let two = Streamed(b!.session)
        b!.session.close()
        a = nil
        b = nil
        var gone = false, onMain = false, deleted = 0
        lane.afterLastSession {
            let main = Thread.isMainThread
            engine.sync { gone = true; onMain = main; deleted = engine.deleted }
        }
        Thread.sleep(forTimeInterval: 0.05)
        check(!engine.sync { gone }, "gone during the prefill")
        running?.cloneGate = nil
        prefill.signal()
        check(eventually { engine.sync { engine.generating } == 1 }, "a runs")
        Thread.sleep(forTimeInterval: 0.02)
        check(!engine.sync { gone }, "gone during the generation")
        running?.finish()
        check(one.wait() && two.wait(), "both end")
        check(eventually { engine.sync { gone } }, "never gone")
        // a's session, its turn's clone and two checks, b's session.
        check(engine.sync { deleted } == 5, "gone after \(deleted) deletes")
        check(!onMain, "on main")
    }),
    ("the engine goes at once when its sessions are gone", {
        let lane = EngineLane()
        var r: Rig? = Rig(lane: lane)
        _ = r!.turn("q1")
        r = nil
        let gone = DispatchSemaphore(value: 0)
        lane.afterLastSession { gone.signal() }
        check(gone.wait(timeout: .now() + 5) == .success, "never gone")
    }),
    ("a stop does not delete the session it stops", {
        let r = Rig()
        weak var running: Fake?
        r.prepare = { if running == nil { $0.reply = .open; running = $0 } }
        let turn = Streamed(r.session)
        check(eventually { r.engine.sync { r.engine.generating } == 1 }, "runs")
        running?.say("hi")
        check(eventually { turn.text == "hi" }, "text")
        running?.onCancel = {
            // While the cancel is sent, the turn ends and the next one takes
            // its session's place.
            running?.finish()
            check(turn.wait(), "ends")
            r.prepare = { _ in }
            check(text(r.turn("q2")) == "ok", "the next turn")
        }
        try r.session.cancelGeneration()
        check(eventually { running == nil }, "deleted")
        check(r.engine.sync { r.engine.deletedOnMain } == 0, "on main")
    }),
    ("events of a closed session are dropped, those of an open one are not", {
        let old = Rig(), new = Rig(engine: old.engine, lane: old.lane)
        var events: [String] = []
        old.session.report { events.append("open") }
        check(onMain { !events.isEmpty }, "the event of an open session")
        old.session.report { events.append("late") } // queued, then the close
        old.session.close()
        old.session.report { events.append("later") }
        new.session.report { events.append("new") }
        check(onMain { events.last == "new" }, "the next session's event")
        check(events == ["open", "new"], "got \(events)")
    }),
    ("events are reported on the main thread", {
        let r = Rig()
        let session = r.session!
        var main: Bool?
        DispatchQueue.global().async { session.report { main = Thread.isMainThread } }
        check(onMain { main != nil } && main == true, "off main")
    }),
    ("the engine goes after a session that is still being made", {
        let engine = Engine(), lane = EngineLane()
        let gate = DispatchSemaphore(value: 0)
        var made = false, kept: InferenceSession?
        final class Model {}
        var model: Model? = Model()
        weak var held = model
        lane.create({ [model] in
            gate.wait()
            return withExtendedLifetime(model) {
                InferenceSession(native: Fake(engine), lane: lane)
            }
        }, then: { result in
            made = true
            kept = try? result.get()
        })
        model = nil
        var gone = false, deleted = 0, modelLeft = true
        lane.afterLastSession {
            let left = held != nil
            engine.sync { gone = true; deleted = engine.deleted; modelLeft = left }
        }
        Thread.sleep(forTimeInterval: 0.05)
        check(!engine.sync { gone }, "gone while a session is made")
        gate.signal()
        check(onMain { made }, "made")
        check(kept != nil, "the session")
        Thread.sleep(forTimeInterval: 0.05)
        check(!engine.sync { gone }, "gone beside the late session")
        kept = nil
        check(eventually { engine.sync { gone } }, "never gone")
        check(deleted == 1, "gone after \(deleted) deletes")
        check(!modelLeft, "the creation still held the model")
    }),
    ("the engine goes after a session that could not be made", {
        let lane = EngineLane()
        let gate = DispatchSemaphore(value: 0)
        final class Model {}
        var model: Model? = Model()
        weak var held = model
        var failure: String?
        lane.create({ [model] in
            gate.wait()
            return try withExtendedLifetime(model) { throw Failure("no memory") }
        }, then: { result in
            if case .failure(let e) = result { failure = e.localizedDescription }
        })
        model = nil
        let lock = NSLock()
        var gone = false, modelLeft = true
        lane.afterLastSession {
            let left = held != nil
            lock.lock(); gone = true; modelLeft = left; lock.unlock()
        }
        func isGone() -> Bool { lock.lock(); defer { lock.unlock() }; return gone }
        Thread.sleep(forTimeInterval: 0.05)
        check(!isGone(), "gone while a session is made")
        gate.signal()
        check(onMain { failure != nil } && failure == "no memory", "its own error")
        check(eventually(isGone), "never gone")
        check(!modelLeft, "the creation still held the model")
    }),
    ("a new session that cannot count is replaced, and deleted by the lane", {
        let a = Rig(), engine = a.engine
        a.keep = true
        a.prepare = { $0.reply = .open }
        let one = Streamed(a.session)
        check(eventually { engine.sync { engine.generating } == 1 }, "a runs")
        var made = 0
        let b = try InferenceSession(lane: a.lane) {
            made += 1
            let fake = Fake(engine)
            if made == 1 { fake.sizeError = "busy" }
            return fake
        }
        check(made == 2, "made \(made)")
        Thread.sleep(forTimeInterval: 0.02)
        check(engine.sync { engine.deletedWhileGenerating } == 0, "deleted while generating")
        check(try b.sizeInTokens(prompt: "") == 0, "the second counts")
        let before = engine.sync { engine.deleted }
        a.clones[0].finish()
        check(one.wait(), "a ends")
        check(eventually { engine.sync { engine.deleted } > before }, "never deleted")
        check(engine.sync { engine.deletedOnMain } == 0, "on main")
    }),
]

@main struct Main {
    static func main() throws {
        for (name, body) in tests {
            let before = failures
            try body()
            print("\(failures == before ? "ok  " : "FAIL") \(name)")
        }
        print("\(tests.count) tests, \(failures) failed checks")
        exit(failures == 0 ? 0 : 1)
    }
}
