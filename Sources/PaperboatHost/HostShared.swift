import AppKit
import PaperboatKit

/// What the sessions of several devices share. This Mac has one pointer,
/// one keyboard, one front app, one input source and one microphone: the
/// devices take turns at them (`InputArbiter`: whoever acted last, and no
/// one breaks into a press or drag under way), and what was there before
/// the first device came is put back once the last stage is gone.
final class HostShared {
    static let host = HostShared()

    private let lock = NSLock()
    private var arbiter = InputArbiter<Session>()
    /// The device that had the keyboard last, still there or not.
    private var lastAtKeyboard: ObjectIdentifier?
    private struct Held { weak var session: Session? }
    /// The sessions under way, in the order they were taken on.
    private var registered: [Held] = []
    /// The app in front before the first window was fetched with focus.
    private var frontBefore: NSRunningApplication?
    /// Main queue. The input source before a device first changed it.
    private var inputSourceBefore: String?

    // MARK: Sessions

    func register(_ session: Session) {
        lock.lock(); defer { lock.unlock() }
        registered.removeAll { $0.session == nil || $0.session === session }
        registered.append(Held(session: session))
    }

    func unregister(_ session: Session) {
        lock.lock(); defer { lock.unlock() }
        registered.removeAll { $0.session == nil || $0.session === session }
        arbiter.forget(session)
    }

    /// The sessions under way, oldest first. Any queue.
    var sessions: [Session] {
        lock.lock(); defer { lock.unlock() }
        return registered.compactMap(\.session)
    }

    // MARK: Pointer and keyboard

    /// Any queue. The session's stage is gone: what it held down is let
    /// go, and it keeps no one out.
    func letGo(_ session: Session) {
        lock.lock(); defer { lock.unlock() }
        arbiter.forget(session)
    }

    /// Any queue. Whether `session`'s input goes through; `accepted` says
    /// whether the keyboard or the pointer just came to it. `fromAnother`:
    /// the keyboard came from another device (gone since, or not), so what
    /// that device left in front is not this one's.
    func admit(_ input: InputArbiter<Session>.Input, from session: Session)
        -> (verdict: InputArbiter<Session>.Verdict, fromAnother: Bool) {
        lock.lock(); defer { lock.unlock() }
        let verdict = arbiter.admit(input, from: session, now: uptime())
        guard case .accepted(keyboard: true, _) = verdict else { return (verdict, false) }
        let me = ObjectIdentifier(session)
        let fromAnother = lastAtKeyboard.map { $0 != me } ?? false
        lastAtKeyboard = me
        return (verdict, fromAnother)
    }

    /// Whether `session` has the keyboard, or nobody has yet.
    func atKeyboard(_ session: Session) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return arbiter.keyboardHolder.map { $0 === session } ?? true
    }

    /// Whether `session` moved the pointer last, or nobody has yet.
    func atPointer(_ session: Session) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return arbiter.pointerHolder.map { $0 === session } ?? true
    }

    /// The session whose device the microphone is with: the one at the
    /// keyboard, else the one that came last.
    var microphoneHolder: Session? {
        lock.lock(); defer { lock.unlock() }
        return arbiter.keyboardHolder ?? registered.last?.session
    }

    /// The session at the keyboard, if anyone is.
    var keyboardHolder: Session? {
        lock.lock(); defer { lock.unlock() }
        return arbiter.keyboardHolder
    }

    // MARK: What goes back afterwards

    /// Any queue. Called as a window is fetched and brought forward: the
    /// app in front then, if this is the first, gets the keyboard back
    /// when the last stage goes.
    func noteFront() {
        lock.lock(); defer { lock.unlock() }
        if frontBefore == nil { frontBefore = NSWorkspace.shared.frontmostApplication }
    }

    /// Main queue. Called before a device changes the input source.
    func noteInputSource() {
        if inputSourceBefore == nil { inputSourceBefore = InputSource.currentID }
    }

    /// Main queue. A stage is gone and its windows are home. When no stage
    /// is left, the app that was in front is in front again, and then (so
    /// that it reaches that app) the input source is what it was.
    func stageClosed() {
        // Entire Screen (entire-screen): a device looking at a display counts as one with a stage.
        guard !sessions.contains(where: { $0.hasStage || $0.showsEntireScreen }) else { return }
        lock.lock()
        let front = frontBefore
        frontBefore = nil
        lock.unlock()
        if let front, !front.isTerminated {
            front.activate()
            Log.info("session: \(front.localizedName ?? "the app") in front again")
        }
        if let before = inputSourceBefore {
            inputSourceBefore = nil
            InputSourceSwitch.shared.select(before)
            Log.info("session: input source back to \(before)")
        }
    }
}
