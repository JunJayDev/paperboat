import AppKit
import PaperboatClientKit
import PaperboatKit

/// Files copied on another Mac (in Finder, with Copy), for ⌘V on this one:
/// fetched as soon as they are copied, and put on this Mac's pasteboard when
/// all are here. Main queue.
///
/// One for all connected Macs, as there is one pasteboard: the latest copy
/// counts, whichever Mac it was made on. Belongs to no stage, so that what
/// was copied outlives the window it was copied in.
final class CopiedFilesPasteboard {
    static let shared = CopiedFilesPasteboard()

    private final class Copy {
        let files: CopiedFiles
        weak var session: RemoteSession?
        let say: (String) -> Void
        var turn = CopiedFilesTurn(changeCount: Clipboard.changeCount)
        var asked = false

        init(files: CopiedFiles, session: RemoteSession, say: @escaping (String) -> Void) {
            self.files = files
            self.session = session
            self.say = say
        }
    }

    /// The latest copy, until something else is copied on that Mac.
    private var current: Copy?
    /// Asked for and not finished, one for each connection at most.
    private var underWay: [Copy] = []
    /// The folder whose files were last put on the pasteboard.
    private var lastPlaced: URL?

    /// One folder for each copy.
    private static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Paperboat/CopiedFiles", isDirectory: true)
    }

    /// The host named the files copied there, or (none) something else was
    /// copied. `address`: how the host is reached, which decides how much is
    /// fetched. `say` shows a notice, and only while `session` is up: a lost
    /// connection has its own.
    func announced(_ files: CopiedFiles, by session: RemoteSession, at address: String, say: @escaping (String) -> Void) {
        guard !files.files.isEmpty else {
            if current?.session === session { current = nil }
            return
        }
        let limit = CopiedFilesRules.limit(for: address)
        guard files.fits, files.totalSize <= limit else {
            Log.info("copied files: \(files.id) not fetched: \(files.files.count) files, \(files.totalSize) bytes, limit \(limit)")
            current = nil
            return say(CopiedFilesCopy.tooLarge(megabytes: limit / 1_000_000))
        }
        // An earlier run's files may be there still; the name of the new ones
        // is about to take their place.
        if lastPlaced == nil { lastPlaced = Self.folderOnPasteboard() }
        let copy = Copy(files: files, session: session, say: say)
        current = copy
        // A host sends one copy after the other and cannot be told to stop:
        // the new one is asked for when the one under way is through, and
        // those made in between are never sent.
        if !underWay.contains(where: { $0.session === session }) { fetch(copy) }
    }

    /// Whether text from this host may be written to the pasteboard: not the
    /// name of files that are on it already.
    func takesText(from session: RemoteSession) -> Bool {
        guard let current, current.session === session else { return true }
        return current.turn.takesText
    }

    /// Text from this host is on the pasteboard. While files copied there are
    /// on their way it is their name, and they may replace it.
    func textArrived(_ content: ClipboardContent, from session: RemoteSession) {
        guard let current, current.session === session else { return }
        current.turn.textWritten(digest: content.digest, changeCount: Clipboard.changeCount)
    }

    private func fetch(_ copy: Copy) {
        guard let session = copy.session else { return }
        copy.asked = true
        underWay.append(copy)
        let folder = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        session.fetchCopiedFiles(copy.files, into: folder, progress: { _ in }, done: { [weak self] urls in
            self?.finished(copy, urls ?? [], in: folder)
        })
    }

    private func finished(_ copy: Copy, _ urls: [URL], in folder: URL) {
        underWay.removeAll { $0 === copy || $0.session == nil }
        if let current, current !== copy, !current.asked, current.session === copy.session { fetch(current) }
        guard !urls.isEmpty else {
            try? FileManager.default.removeItem(at: folder)
            // The word that the connection is lost comes right after this
            // one, and then there is nothing to say.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.current === copy else { return }
                self.current = nil
                copy.say(CopiedFilesCopy.failed)
            }
            return
        }
        guard current === copy,
              copy.turn.filesArrived(changeCount: Clipboard.changeCount,
                                     remoteDigest: Clipboard.isFromAnotherDevice ? Clipboard.read()?.digest : nil) else {
            Log.info("copied files: \(copy.files.id) came after a newer copy; dropped")
            try? FileManager.default.removeItem(at: folder)
            return
        }
        urls.forEach(Self.markDownloaded)
        // The files there until now may just have been pasted: their hour
        // starts here.
        if let lastPlaced { Self.touch(lastPlaced) }
        guard Clipboard.writeFetchedFiles(urls) else {
            Log.error("copied files: the pasteboard did not take \(copy.files.id)")
            try? FileManager.default.removeItem(at: folder)
            return copy.say(CopiedFilesCopy.failed)
        }
        lastPlaced = folder
        Log.info("copied files: \(urls.count) files of \(copy.files.id) are on the pasteboard")
        removeOldFolders()
    }

    // MARK: Folders

    /// At start, and when a newer copy is here.
    func removeOldFolders() {
        DispatchQueue.global(qos: .utility).async {
            let folders = (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
            let used = folders.map { (url: $0, lastUsed: Self.lastUsed($0)) }
            // The pasteboard is looked into only when there is something to
            // remove: the system may ask the user about each app that does.
            guard !CopiedFilesRules.outdated(used, held: [], now: Date()).isEmpty else { return }
            DispatchQueue.main.async {
                for folder in CopiedFilesRules.outdated(used, held: Clipboard.localFiles(), now: Date()) {
                    Log.info("copied files: removing \(folder.lastPathComponent)")
                    try? FileManager.default.removeItem(at: folder)
                }
            }
        }
    }

    /// The folder of the files on the pasteboard, when they are Paperboat's.
    private static func folderOnPasteboard() -> URL? {
        let root = Self.root.resolvingSymlinksInPath().path + "/"
        return Clipboard.localFiles().first { $0.resolvingSymlinksInPath().path.hasPrefix(root) }?.deletingLastPathComponent()
    }

    /// When files were last put into the folder or read from it, or it was
    /// `touch`ed; now, when that cannot be told.
    private static func lastUsed(_ folder: URL) -> Date {
        guard let changed = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return Date() }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentAccessDateKey])) ?? []
        return files.compactMap { try? $0.resourceValues(forKeys: [.contentAccessDateKey]).contentAccessDate }
            .reduce(changed) { max($0, $1) }
    }

    private static func touch(_ folder: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: folder.path)
    }

    /// As the host marks what it is sent (`FileReceiver`): Gatekeeper checks
    /// an app among the files before it first opens here.
    private static func markDownloaded(_ url: URL) {
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Paperboat",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        var url = url
        try? url.setResourceValues(values)
    }
}

enum CopiedFilesCopy {
    static func tooLarge(megabytes: Int) -> String {
        L("拷贝的文件未传到这台 Mac：一次最多 \(megabytes) MB、\(FileDrop.maxFiles) 个文件。", "The copied files were not brought to this Mac. The limit is \(megabytes) MB and \(FileDrop.maxFiles) files at a time.")
    }
    static var failed: String { L("无法将拷贝的文件传到这台 Mac。", "The copied files could not be brought to this Mac.") }
}
