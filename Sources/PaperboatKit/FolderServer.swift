#if os(macOS)
import Foundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Which paths a client may name: those inside one of a few roots (for
/// Paperboat Host the home folder and /Volumes), with nothing hidden below
/// the root. A path is taken as it really is, its `..` and symbolic links
/// resolved, before it is checked; whatever is done is then done at that
/// real path.
public struct FolderAccess {
    /// Real paths, without a trailing slash.
    public let roots: [String]

    public init(roots: [URL]) {
        self.roots = roots.map { Self.real($0.path) ?? $0.standardizedFileURL.path }
            .filter { $0 != "/" && !$0.isEmpty }
    }

    /// The real path of `path`, if a client may have it.
    public func resolve(_ path: String) -> Result<String, FolderFailure> {
        guard path.hasPrefix("/"), !path.contains("\u{0}"), path.utf8.count < Int(PATH_MAX) else {
            return .failure(.notAllowed)
        }
        let lexical = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let real = Self.real(lexical) else {
            let error = errno
            // Within the roots, as far as it is there: say what went wrong.
            var existing = lexical, rest: [String] = []
            while existing != "/", Self.real(existing) == nil {
                rest.insert((existing as NSString).lastPathComponent, at: 0)
                existing = (existing as NSString).deletingLastPathComponent
            }
            let wanted = ([Self.real(existing) ?? existing] + rest).joined(separator: "/")
            guard allowed(wanted) else { return .failure(.notAllowed) }
            return .failure(error == EACCES || error == EPERM ? .noAccess : .notFound)
        }
        return allowed(real) ? .success(real) : .failure(.notAllowed)
    }

    /// As `resolve`, for renaming or removing: a symbolic link is taken
    /// itself, as Finder takes it, and not what it points to.
    public func resolveItem(_ path: String) -> Result<String, FolderFailure> {
        guard path.hasPrefix("/"), !path.contains("\u{0}"), path.utf8.count < Int(PATH_MAX) else {
            return .failure(.notAllowed)
        }
        let lexical = URL(fileURLWithPath: path).standardizedFileURL.path
        var item = stat()
        guard lstat(lexical, &item) == 0, item.st_mode & S_IFMT == S_IFLNK else { return resolve(path) }
        return resolve((lexical as NSString).deletingLastPathComponent).flatMap { folder in
            let link = (folder as NSString).appendingPathComponent((lexical as NSString).lastPathComponent)
            return allowed(link) ? .success(link) : .failure(.notAllowed)
        }
    }

    /// Inside a root, with nothing hidden below it.
    private func allowed(_ real: String) -> Bool {
        guard let root = root(of: real) else { return false }
        return !real.dropFirst(root.count).split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// The root `path` lies in (or is), if any.
    public func root(of path: String) -> String? {
        roots.first { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// `realpath(3)`: every symbolic link and `..` resolved, nil when the
    /// path is not there (or cannot be looked into: `errno` says).
    public static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// Serves one client the folders `FolderAccess` lets it have: lists them,
/// reads pieces of files, draws small pictures of pictures and films, and
/// makes the few changes a client may ask for. Paperboat Host and the mock
/// each have one for every client that asked (`Hello.folders`).
///
/// The work is done on queues of its own: listing a folder can wait on the
/// Mac's privacy prompt, a picture on Quick Look, a read on a slow disk.
public final class FolderServer {
    public struct Setup {
        public var roots: [URL]
        /// The folder disks are mounted in (/Volumes): a disk itself stays
        /// where it is.
        public var disks: URL?
        /// The places to start from, as they are now.
        public var places: () -> [FolderPlace]
        /// Moves an item to the Trash: the Mac's own, for Paperboat Host.
        public var trash: (URL) throws -> Void
        public var log: (String) -> Void

        public init(roots: [URL], disks: URL? = nil, places: @escaping () -> [FolderPlace], trash: @escaping (URL) throws -> Void,
                    log: @escaping (String) -> Void) {
            self.roots = roots
            self.disks = disks
            self.places = places
            self.trash = trash
            self.log = log
        }
    }

    public let access: FolderAccess
    private let setup: Setup
    private let connection: PaperboatConnection
    private let queue = DispatchQueue(label: "paperboat.folders", qos: .userInitiated)
    private let readQueue = DispatchQueue(label: "paperboat.folders.read", qos: .userInitiated)
    private let thumbnailQueue = DispatchQueue(label: "paperboat.folders.thumbnails", qos: .utility)
    private let lock = NSLock()
    private var thumbnailsWanted: [String] = []
    private var thumbnailSide = 128
    private var drawing = false

    public init(_ setup: Setup, connection: PaperboatConnection) {
        self.setup = setup
        access = FolderAccess(roots: setup.roots)
        self.connection = connection
    }

    /// Any queue. Every request but `upload`, which goes through
    /// `checkUpload` and the host's file intake.
    public func handle(_ request: FolderRequest) {
        switch request {
        case .places:
            queue.async { self.reply(.places(self.setup.places())) }
        case .list(let path):
            queue.async { self.reply(.listing(self.list(path))) }
        case .read(let read):
            readQueue.async { self.read(read) }
        case .thumbnails(let request):
            wantThumbnails(request)
        case .action(let action):
            queue.async {
                let result = self.act(action)
                self.setup.log("folders: action \(action.id): \(result.failure.map { "\($0)" } ?? "done")")
                self.reply(.actionDone(result))
            }
        case .upload(let drop):
            setup.log("folders: an upload \(drop.id) reached the server; uploads go through checkUpload")
            connection.send(HostMessage.filesDropped(FileDropResult(id: drop.id, saved: false, taken: false)))
        }
    }

    private func reply(_ reply: FolderReply) {
        guard !connection.isClosed else { return }
        connection.send(HostMessage.folders(reply))
    }

    // MARK: Listing

    private static let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey,
                                                 .contentModificationDateKey, .contentTypeKey, .isRegularFileKey]

    /// What `path` holds, hidden items left out. The listing keeps the path
    /// as asked; its items' paths are real ones.
    public func list(_ path: String) -> FolderListing {
        let real: String
        switch access.resolve(path) {
        case .success(let resolved): real = resolved
        case .failure(let failure):
            setup.log("folders: list \(path): \(failure)")
            return FolderListing(path: path, name: (path as NSString).lastPathComponent, entries: [], failure: failure)
        }
        let folder = URL(fileURLWithPath: real, isDirectory: true)
        let name = FileManager.default.displayName(atPath: real)
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Self.keys,
                                                               options: [.skipsHiddenFiles])
        } catch {
            let failure = Self.failure(error)
            setup.log("folders: list \(real): \(failure) (\(error.localizedDescription))")
            return FolderListing(path: path, name: name, entries: [], failure: failure == .notFound && !isFolder(real) ? .notAFolder : failure)
        }
        var entries: [FolderEntry] = []
        entries.reserveCapacity(min(urls.count, FolderListing.maxEntries))
        for url in urls.prefix(FolderListing.maxEntries) {
            if let entry = entry(url) { entries.append(entry) }
        }
        let leftOut = urls.count > FolderListing.maxEntries ? urls.count - FolderListing.maxEntries : nil
        setup.log("folders: list \(real): \(entries.count) items")
        return FolderListing(path: path, name: name, entries: entries, leftOut: leftOut)
    }

    private func entry(_ url: URL) -> FolderEntry? {
        guard var values = try? url.resourceValues(forKeys: Set(Self.keys)) else { return nil }
        if values.isSymbolicLink == true {
            // As what it points to; whether that may be opened is decided
            // when it is opened.
            guard let target = FolderAccess.real(url.path),
                  let pointed = try? URL(fileURLWithPath: target).resourceValues(forKeys: Set(Self.keys)) else { return nil }
            values = pointed
        }
        let folder = values.isDirectory == true && values.isPackage != true
        return FolderEntry(name: url.lastPathComponent, path: url.path, isFolder: folder,
                           size: folder || values.isRegularFile != true ? nil : values.fileSize,
                           modified: values.contentModificationDate, type: values.contentType?.identifier)
    }

    private func isFolder(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    // MARK: Reading

    /// One piece of a file, in one frame.
    private func read(_ read: FileRead) {
        guard !connection.isClosed else { return }
        func fail(_ failure: FolderFailure) {
            setup.log("folders: read \(read.id) of \(read.path) at \(read.offset): \(failure)")
            reply(.readFailed(id: read.id, failure: failure))
        }
        let real: String
        switch access.resolve(read.path) {
        case .success(let resolved): real = resolved
        case .failure(let failure): return fail(failure)
        }
        guard let values = try? URL(fileURLWithPath: real).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return fail(.notFound) }
        guard let span = FileRead.span(offset: read.offset, length: read.length, size: size) else { return fail(.failed) }
        var bytes = Data()
        if !span.isEmpty {
            do {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: real))
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(span.lowerBound))
                bytes = try handle.read(upToCount: span.count) ?? Data()
            } catch {
                return fail(Self.failure(error))
            }
        }
        let header = FileChunkHeader(drop: read.id, file: FileRead.frameMark, offset: UInt64(span.lowerBound))
        connection.send(.file, header.encoded(with: bytes))
    }

    // MARK: Pictures

    private func wantThumbnails(_ request: ThumbnailRequest) {
        let start: Bool = lock.withLock {
            thumbnailsWanted = Array(request.paths.prefix(ThumbnailRequest.maxPaths))
            thumbnailSide = min(max(request.side, ThumbnailRequest.sides.lowerBound), ThumbnailRequest.sides.upperBound)
            defer { drawing = true }
            return !drawing
        }
        if start { thumbnailQueue.async { self.drawThumbnails() } }
    }

    private func drawThumbnails() {
        while true {
            let next: (String, Int)? = lock.withLock {
                guard !thumbnailsWanted.isEmpty, !connection.isClosed else {
                    thumbnailsWanted = []
                    drawing = false
                    return nil
                }
                return (thumbnailsWanted.removeFirst(), thumbnailSide)
            }
            guard let (path, side) = next else { return }
            reply(.thumbnail(FolderThumbnail(path: path, jpeg: thumbnail(path, side: side))))
        }
    }

    /// Only of pictures, films and PDFs: what Quick Look draws, else (for a
    /// picture) what Image I/O does.
    private func thumbnail(_ path: String, side: Int) -> Data? {
        guard case .success(let real) = access.resolve(path) else { return nil }
        let url = URL(fileURLWithPath: real)
        guard let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isRegularFileKey]), values.isRegularFile == true,
              let type = values.contentType, [.image, .movie, .pdf].contains(where: type.conforms(to:)) else { return nil }
        let done = DispatchSemaphore(value: 0)
        var image: CGImage?
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: 1,
                                                   representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            image = representation?.cgImage
            done.signal()
        }
        if done.wait(timeout: .now() + 8) == .timedOut {
            QLThumbnailGenerator.shared.cancel(request)
        }
        if image == nil, type.conforms(to: .image), let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
            ] as CFDictionary)
        }
        guard let image else { return nil }
        return Self.jpeg(image)
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: Changes

    /// The roots and the places stay where they are, and so does every disk
    /// (what lies right in /Volumes).
    private func isProtected(_ real: String) -> Bool {
        if access.roots.contains(real) || (real as NSString).deletingLastPathComponent == disks { return true }
        return setup.places().contains { FolderAccess.real($0.path) == real }
    }

    private var disks: String? { setup.disks.map { FolderAccess.real($0.path) ?? $0.path } }

    public func act(_ action: FolderAction) -> FolderActionResult {
        func done(_ failure: FolderFailure?, _ path: String? = nil) -> FolderActionResult {
            FolderActionResult(id: action.id, failure: failure, path: path)
        }
        switch action.kind {
        case .newFolder(let folder, let name):
            guard FolderNames.valid(name) else { return done(.badName) }
            let real: String
            switch access.resolve(folder) {
            case .success(let resolved): real = resolved
            case .failure(let failure): return done(failure)
            }
            guard isFolder(real) else { return done(.notAFolder) }
            let target = FileIntake.unused(name, in: URL(fileURLWithPath: real, isDirectory: true))
            do {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                setup.log("folders: made \(target.path)")
                return done(nil, target.path)
            } catch {
                return done(Self.failure(error))
            }
        case .rename(let path, let name):
            guard FolderNames.valid(name) else { return done(.badName) }
            let real: String
            switch access.resolveItem(path) {
            case .success(let resolved): real = resolved
            case .failure(let failure): return done(failure)
            }
            guard !isProtected(real) else { return done(.protected) }
            let target = ((real as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
            guard target != real else { return done(nil, real) }
            // On a disk that does not tell case apart, "a" and "A" are one
            // item: a rename that only changes case is no clash.
            var taken = stat()
            if lstat(target, &taken) == 0, !Self.sameItem(target, real) {
                return done(.nameTaken)
            }
            guard rename(real, target) == 0 else {
                return done(errno == EACCES || errno == EPERM ? .noAccess : errno == ENOENT ? .notFound : .failed)
            }
            setup.log("folders: renamed \(real) to \(name)")
            return done(nil, target)
        case .trash(let paths):
            var first: FolderFailure?
            for path in paths {
                let real: String
                switch access.resolveItem(path) {
                case .success(let resolved): real = resolved
                case .failure(let failure):
                    first = first ?? failure
                    continue
                }
                guard !isProtected(real) else {
                    first = first ?? .protected
                    continue
                }
                do {
                    try setup.trash(URL(fileURLWithPath: real))
                    setup.log("folders: moved \(real) to the Trash")
                } catch {
                    first = first ?? Self.failure(error)
                }
            }
            return done(first)
        }
    }

    private static func sameItem(_ a: String, _ b: String) -> Bool {
        var first = stat(), second = stat()
        guard lstat(a, &first) == 0, lstat(b, &second) == 0 else { return false }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    // MARK: Files sent into a folder

    /// The drop, its folder checked and made real, to go to the host's file
    /// intake; nil when the folder is not one the client may have.
    public func checkUpload(_ drop: FileDrop) -> FileDrop? {
        guard let folder = drop.folder, case .success(let real) = access.resolve(folder), isFolder(real) else {
            setup.log("folders: upload \(drop.id) into \(drop.folder ?? "nothing") refused")
            return nil
        }
        var checked = drop
        checked.folder = real
        checked.saveOnly = true
        setup.log("folders: upload \(drop.id): \(drop.files.count) files, \(drop.totalSize) bytes into \(real)")
        return checked
    }

    /// Where the files of a drop go: its folder, checked again, or nil.
    public static func destination(of drop: FileDrop, access: FolderAccess) -> URL? {
        guard let folder = drop.folder, case .success(let real) = access.resolve(folder) else { return nil }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &directory), directory.boolValue else { return nil }
        return URL(fileURLWithPath: real, isDirectory: true)
    }

    // MARK: Failures

    static func failure(_ error: Error) -> FolderFailure {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: error.code) {
            case .fileReadNoPermission, .fileWriteNoPermission: return .noAccess
            case .fileNoSuchFile, .fileReadNoSuchFile: return .notFound
            case .fileWriteFileExists: return .nameTaken
            default: break
            }
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error { return failure(underlying) }
        }
        if error.domain == NSPOSIXErrorDomain {
            switch Int32(error.code) {
            case EACCES, EPERM: return .noAccess
            case ENOENT: return .notFound
            case EEXIST, ENOTEMPTY: return .nameTaken
            case ENOTDIR: return .notAFolder
            default: break
            }
        }
        return .failed
    }
}
#endif
