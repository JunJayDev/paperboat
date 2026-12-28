import CryptoKit
import Foundation

/// Which pictures of windows one client has, so that its window list, which
/// asks for all of them every few seconds, gets only those that have changed.
///
/// The client keeps a window's picture until a window list comes without the
/// window. What is sent and what is noted here must therefore keep the same
/// order: `listed` right before a list is sent, `went` right before a
/// picture is.
public struct SentPictures {
    private var sent: [UInt32: Data] = [:]
    /// Taken for sending and not sent yet.
    private var waiting: [UInt32: Data] = [:]
    private var leading: [UInt32] = []

    public init() {}

    /// Tells one picture from another: the same window drawn the same way
    /// gives the same JPEG.
    public static func mark(of jpeg: Data) -> Data { Data(SHA256.hash(data: jpeg)) }

    /// Whether this picture of a window is to be sent: not when the client
    /// has it, or it is on its way.
    public mutating func offer(_ window: UInt32, mark: Data) -> Bool {
        guard mark != waiting[window] ?? sent[window] else { return false }
        waiting[window] = mark
        return true
    }

    /// The picture last offered of this window is being sent.
    public mutating func went(_ window: UInt32) {
        // Without one here the window left the list in the meantime, and
        // the client forgets this picture with the next list.
        guard let mark = waiting.removeValue(forKey: window) else { return }
        sent[window] = mark
    }

    /// The pictures still waiting are not sent after all.
    public mutating func dropWaiting() { waiting = [:] }

    /// A list of these windows is being sent: the client drops the pictures
    /// of all others.
    ///
    /// `leading`: the windows fetched by the client and the first of the
    /// list. The iPhone app takes the picture that stands for the Mac from
    /// theirs, at the moment one arrives, so when these change, theirs are
    /// sent once more.
    public mutating func listed(_ windows: [UInt32], leading: [UInt32]) {
        let there = Set(windows)
        sent = sent.filter { there.contains($0.key) }
        waiting = waiting.filter { there.contains($0.key) }
        guard leading != self.leading else { return }
        self.leading = leading
        for window in leading { sent[window] = nil }
    }
}
