import Foundation
import PaperboatKit

/// Reads of files on the host, a piece at a time (`FolderRequest.read`):
/// who waits for which, the bytes as they come, and reads that will not
/// come (an answer saying so, the connection gone, nothing for long).
public final class FolderReads {
    public typealias Done = (Result<Data, FolderFailure>) -> Void

    private struct Waiting {
        let read: FileRead
        let queue: DispatchQueue
        let done: Done
        let asked: Double
    }
    private let lock = NSLock()
    private var waiting: [UInt32: Waiting] = [:]
    private var next = UInt32.random(in: 1...(UInt32.max / 2))
    private var sweeper: DispatchSourceTimer?
    private var isClosed: () -> Bool = { false }
    private let sweeperQueue = DispatchQueue(label: "paperboat.client.folders.reads", qos: .utility)

    /// A read with no answer for this long is given up.
    public static var patience = 30.0

    init() {}

    /// Any queue. Sends the read; `done` is called once on `queue`.
    func start(path: String, offset: Int, length: Int, queue: DispatchQueue, isClosed: @escaping () -> Bool,
               send: (FileRead) -> Void, done: @escaping Done) -> UInt32 {
        let read: FileRead = lock.withLock {
            next = next == UInt32.max ? 1 : next + 1
            let read = FileRead(id: next, path: path, offset: offset, length: min(length, FileRead.maxLength))
            waiting[read.id] = Waiting(read: read, queue: queue, done: done, asked: uptime())
            self.isClosed = isClosed
            if sweeper == nil { startSweeper() }
            return read
        }
        send(read)
        return read.id
    }

    /// Network queue: a read's bytes.
    func receive(_ header: FileChunkHeader, _ bytes: Data) {
        guard let entry = lock.withLock({ waiting.removeValue(forKey: header.drop) }) else { return }
        guard Int(header.offset) == entry.read.offset else {
            return entry.queue.async { entry.done(.failure(.failed)) }
        }
        entry.queue.async { entry.done(.success(bytes)) }
    }

    /// Network queue: the host could not read it.
    func failed(_ id: UInt32, _ failure: FolderFailure) {
        guard let entry = lock.withLock({ waiting.removeValue(forKey: id) }) else { return }
        entry.queue.async { entry.done(.failure(failure)) }
    }

    /// Any queue. Its answer, if one still comes, is thrown away; `done` is not called.
    public func cancel(_ id: UInt32) {
        lock.withLock { _ = waiting.removeValue(forKey: id) }
    }

    private func startSweeper() {
        let timer = DispatchSource.makeTimerSource(queue: sweeperQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.sweep() }
        sweeper = timer
        timer.resume()
    }

    private func sweep() {
        let now = uptime()
        let given: [Waiting] = lock.withLock {
            let closed = isClosed()
            let late = waiting.filter { closed || now - $0.value.asked > Self.patience }
            for id in late.keys { waiting[id] = nil }
            if waiting.isEmpty {
                sweeper?.cancel()
                sweeper = nil
            }
            return Array(late.values)
        }
        for entry in given { entry.queue.async { entry.done(.failure(.failed)) } }
    }
}

extension RemoteSession {
    /// Network queue. The host's answers about its folders.
    func receiveFolders(_ reply: FolderReply) {
        if case .readFailed(let id, let failure) = reply { return folderReads.failed(id, failure) }
        DispatchQueue.main.async { self.onFolders?(reply) }
    }

    /// Asks the host for a request about its folders. Only for a host whose
    /// `Welcome.folders` is true.
    public func send(_ request: FolderRequest) {
        send(.folders(request))
    }

    /// Reads `length` bytes (at most `FileRead.maxLength`) of a file on the
    /// host from `offset`, for a host whose `Welcome.folders` is true.
    /// `done` is called once, on `queue`, with the bytes (fewer at the end of
    /// the file) or why not. Returns the read's id, for `cancelRead`.
    @discardableResult
    public func readFile(_ path: String, offset: Int, length: Int, queue: DispatchQueue = .main,
                         done: @escaping FolderReads.Done) -> UInt32 {
        folderReads.start(path: path, offset: offset, length: length, queue: queue,
                          isClosed: { [weak self] in self?.folderConnection?.isClosed ?? true },
                          send: { send(.folders(.read($0))) }, done: done)
    }

    public func cancelRead(_ id: UInt32) {
        folderReads.cancel(id)
    }

    /// Sends files into a folder on the host, for a host whose
    /// `Welcome.folders` is true: as `sendFiles` does, with the folder in
    /// the drop. Files of a name already there get another, as Finder
    /// names a copy. The host's answer arrives at `onFilesDropped`.
    @discardableResult
    public func sendFiles(_ files: [OutgoingFile], intoFolder folder: String,
                          progress: @escaping (Double) -> Void = { _ in },
                          sent: @escaping (Bool) -> Void = { _ in }) -> UInt32? {
        guard let connection = folderConnection else { return nil }
        let sizes = files.map { (try? $0.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil }
        guard !files.isEmpty, files.count <= FileDrop.maxFiles, sizes.allSatisfy({ $0 != nil }) else { return nil }
        let id = UInt32.random(in: 1...UInt32.max)
        var drop = FileDrop(id: id, x: 0, y: 0,
                            files: zip(files, sizes).map { FileDrop.File(name: FileDrop.safeName($0.name), size: $1 ?? 0) },
                            saveOnly: true)
        drop.folder = folder
        guard drop.totalSize <= FileDrop.limit else { return nil }
        send(.folders(.upload(drop)))
        Log.info("net: upload \(id): \(files.count) files, \(drop.totalSize) bytes into \(folder)")
        FileSender.send(files.map(\.url), as: drop, over: connection, progress: progress, sent: sent)
        return id
    }
}

/// A file on the host copied here a piece at a time, several pieces on
/// their way at once, written in order.
public final class FileDownload {
    private let session: RemoteSession
    private let path: String
    private let size: Int
    private let target: URL
    private let window: Int
    private let queue = DispatchQueue(label: "paperboat.client.download", qos: .userInitiated)
    private var handle: FileHandle?
    private var nextOffset = 0
    private var written = 0
    private var arrived: [Int: Data] = [:]
    private var inFlight: [Int: UInt32] = [:]
    private var finished = false
    private var lastReport = 0.0

    /// Main queue: bytes in so far.
    public var onProgress: ((Int) -> Void)?
    /// Main queue, once: the file, or why not. Not after `cancel`.
    public var onDone: ((Result<URL, FolderFailure>) -> Void)?

    /// `size`: the file's size as listed; that many bytes are fetched.
    public init(session: RemoteSession, path: String, size: Int, to target: URL, window: Int = 8) {
        self.session = session
        self.path = path
        self.size = max(size, 0)
        self.target = target
        self.window = max(window, 1)
    }

    public func start() {
        queue.async {
            do {
                try FileManager.default.createDirectory(at: self.target.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard FileManager.default.createFile(atPath: self.target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                self.handle = try FileHandle(forWritingTo: self.target)
            } catch {
                return self.finish(.failure(.failed))
            }
            self.fill()
        }
    }

    /// Stops asking; what came is thrown away.
    public func cancel() {
        queue.async {
            guard !self.finished else { return }
            self.finished = true
            for id in self.inFlight.values { self.session.cancelRead(id) }
            self.inFlight = [:]
            try? self.handle?.close()
            try? FileManager.default.removeItem(at: self.target)
        }
    }

    private func fill() {
        guard !finished else { return }
        if written >= size, inFlight.isEmpty { return finish(.success(target)) }
        while inFlight.count < window, nextOffset < size {
            let offset = nextOffset
            let length = min(FileRead.maxLength, size - offset)
            nextOffset += length
            inFlight[offset] = session.readFile(path, offset: offset, length: length, queue: queue) { [weak self] result in
                self?.arrived(offset, length, result)
            }
        }
    }

    private func arrived(_ offset: Int, _ length: Int, _ result: Result<Data, FolderFailure>) {
        guard !finished, inFlight.removeValue(forKey: offset) != nil else { return }
        switch result {
        case .failure(let failure):
            return finish(.failure(failure))
        case .success(let bytes):
            // Shorter than asked: the file got smaller on the host.
            guard bytes.count == length else { return finish(.failure(.failed)) }
            arrived[offset] = bytes
        }
        while let bytes = arrived.removeValue(forKey: written) {
            do {
                try handle?.write(contentsOf: bytes)
            } catch {
                return finish(.failure(.failed))
            }
            written += bytes.count
        }
        let now = uptime()
        if now - lastReport > 0.1 {
            lastReport = now
            let written = written
            DispatchQueue.main.async { self.onProgress?(written) }
        }
        fill()
    }

    private func finish(_ result: Result<URL, FolderFailure>) {
        guard !finished else { return }
        finished = true
        for id in inFlight.values { session.cancelRead(id) }
        inFlight = [:]
        try? handle?.close()
        handle = nil
        if case .failure = result { try? FileManager.default.removeItem(at: target) }
        let written = written
        DispatchQueue.main.async {
            if case .success = result { self.onProgress?(written) }
            self.onDone?(result)
        }
    }
}
