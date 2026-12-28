import Foundation

/// Whether files copied on the host may still take this Mac's pasteboard
/// once they are here. They were on their way for a while, and what the user
/// copied on this Mac meanwhile is newer and stays. The pasteboard's change
/// count tells, with two exceptions that are no copy made here: the name of
/// the copied file, which the host sends as text, and the same name brought
/// by Universal Clipboard.
public struct CopiedFilesTurn {
    /// The change count as the host's copy found it, or as its text left it.
    private var changeCount: Int
    private var textDigest: Data?
    /// The files are on the pasteboard, or came too late for it.
    private var settled = false

    /// The host has just named the files.
    public init(changeCount: Int) {
        self.changeCount = changeCount
    }

    /// Whether text from the same host may be written. A host names the files
    /// of a copy, or says there are none, before it sends the text of that
    /// copy: text without such word belongs to the files, and must not take
    /// their place once they are on the pasteboard.
    public var takesText: Bool { !settled }

    /// The text of this copy is on the pasteboard now.
    public mutating func textWritten(digest: Data, changeCount: Int) {
        textDigest = digest
        self.changeCount = changeCount
    }

    /// The files are here. `remoteDigest`: what Universal Clipboard brought,
    /// nil when the pasteboard's contents did not come that way; asked for
    /// only when the change count does not settle it. True once at most.
    public mutating func filesArrived(changeCount: Int, remoteDigest: @autoclosure () -> Data?) -> Bool {
        guard !settled else { return false }
        settled = true
        if changeCount == self.changeCount { return true }
        guard let textDigest else { return false }
        return remoteDigest() == textDigest
    }
}

/// What is fetched by itself when files are copied on the host, and how long
/// it is kept.
public enum CopiedFilesRules {
    /// The most one copy may carry to be fetched without being asked for:
    /// what is here within some ten seconds, for a paste usually follows the
    /// copy closely. That is about 200 MB over Wi-Fi. Through Tailscale, often
    /// a home connection's upload or a relay, 25 MB takes as long, and more
    /// would slow the picture for files that may never be pasted.
    public static func limit(for address: String) -> Int {
        HostDirectory.isNear(address) ? 200_000_000 : 25_000_000
    }

    /// An app may still be reading files pasted this long ago.
    public static let kept: TimeInterval = 3600

    /// The folders that can go: none that holds a file in `held` (what is on
    /// the pasteboard), none used within the last hour.
    public static func outdated(_ folders: [(url: URL, lastUsed: Date)], held: [URL], now: Date) -> [URL] {
        let held = held.map { $0.resolvingSymlinksInPath().path }
        return folders.filter { folder in
            let path = folder.url.resolvingSymlinksInPath().path + "/"
            return now.timeIntervalSince(folder.lastUsed) > kept && !held.contains { $0.hasPrefix(path) }
        }.map { $0.url }
    }
}
