import Foundation
import Network
import XCTest
import PaperboatKit
@testable import PaperboatClientKit

/// The Mac's folders over a real connection on this Mac's loopback: a
/// stand-in host serving made-up files with `FolderServer`, and the client's
/// `RemoteSession`. Reads come back in their own frames, partial at the end,
/// refused outside the roots; a download arrives byte for byte.
final class FolderWireTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var host: FolderHost!
    private var session: RemoteSession!
    private let key = PaperboatSecurity.PreSharedKey(identity: "folder-test-device", secret: Data(repeating: 7, count: 32))

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("FolderWireTests-\(UUID().uuidString)", isDirectory: true)
        home = base.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Movies"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("outside"), withIntermediateDirectories: true)
        // Byte i is i % 251, as the mock's counting file.
        try Data((0..<1_000_003).map { UInt8($0 % 251) }).write(to: home.appendingPathComponent("Movies/count.bin"))
        try Data("made-up secret".utf8).write(to: base.appendingPathComponent("outside/secret.txt"))
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Movies/Out"),
                                                   withDestinationURL: base.appendingPathComponent("outside"))
        host = FolderHost(roots: [home], key: key)
        XCTAssertTrue(host.start())

        session = RemoteSession(host: "127.0.0.1", port: host.port)
        let ready = expectation(description: "welcome")
        session.onState = { state in
            if case .ready(let welcome) = state {
                XCTAssertEqual(welcome.folders, true)
                ready.fulfill()
            }
        }
        var hello = Hello(version: Paperboat.protocolVersion, clientName: "Folder Test")
        hello.folders = true
        session.connect(hello: hello, key: key)
        wait(for: [ready], timeout: 10)
    }

    override func tearDown() {
        session?.disconnect()
        host?.stop()
        try? FileManager.default.removeItem(at: base)
    }

    private var countPath: String { home.appendingPathComponent("Movies/count.bin").path }

    private func read(_ path: String, offset: Int, length: Int) -> Result<Data, FolderFailure>? {
        let done = expectation(description: "read")
        var result: Result<Data, FolderFailure>?
        session.readFile(path, offset: offset, length: length) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return result
    }

    private func pattern(_ range: Range<Int>) -> Data { Data(range.map { UInt8($0 % 251) }) }

    func testReadsGetTheBytesAskedForAndNoMore() throws {
        XCTAssertEqual(try read(countPath, offset: 0, length: 2)?.get(), pattern(0..<2))
        XCTAssertEqual(try read(countPath, offset: 500_000, length: 70_000)?.get(), pattern(500_000..<570_000))
        // No more than one piece, however much is asked for.
        XCTAssertEqual(try read(countPath, offset: 10, length: 10 << 20)?.get(), pattern(10..<(10 + FileRead.maxLength)))
        // The end of the file: what there is; past it: nothing.
        XCTAssertEqual(try read(countPath, offset: 1_000_000, length: 100)?.get(), pattern(1_000_000..<1_000_003))
        XCTAssertEqual(try read(countPath, offset: 1_000_003, length: 100)?.get(), Data())
        guard case .failure(.failed) = read(countPath, offset: 1_000_004, length: 1) else { return XCTFail("past the end") }
    }

    func testReadsOutsideTheRootsAreRefused() {
        let throughLink = home.appendingPathComponent("Movies/Out/secret.txt").path
        guard case .failure(.notAllowed) = read(throughLink, offset: 0, length: 100) else { return XCTFail("through the link") }
        guard case .failure(.notAllowed) = read(base.appendingPathComponent("outside/secret.txt").path, offset: 0, length: 100)
        else { return XCTFail("outside") }
        guard case .failure(.notAllowed) = read(home.path + "/../outside/secret.txt", offset: 0, length: 100)
        else { return XCTFail("up and out") }
        guard case .failure(.notFound) = read(home.appendingPathComponent("Movies/gone.bin").path, offset: 0, length: 1)
        else { return XCTFail("gone") }
    }

    func testListingAndADownloadByteForByte() throws {
        let listed = expectation(description: "listing")
        session.onFolders = { reply in
            guard case .listing(let listing) = reply else { return }
            XCTAssertEqual(listing.entries.map(\.name).sorted(), ["Out", "count.bin"])
            XCTAssertEqual(listing.entries.first { $0.name == "count.bin" }?.size, 1_000_003)
            listed.fulfill()
        }
        session.send(.list(path: home.appendingPathComponent("Movies").path))
        wait(for: [listed], timeout: 10)

        let target = base.appendingPathComponent("downloaded/count.bin")
        let download = FileDownload(session: session, path: countPath, size: 1_000_003, to: target, window: 4)
        let done = expectation(description: "download")
        var progress: [Int] = []
        download.onProgress = { progress.append($0) }
        download.onDone = { result in
            XCTAssertEqual(try? result.get(), target)
            done.fulfill()
        }
        download.start()
        wait(for: [done], timeout: 20)
        XCTAssertEqual(try Data(contentsOf: target), pattern(0..<1_000_003))
        XCTAssertEqual(progress.last, 1_000_003)
    }

    func testACancelledDownloadLeavesNothing() throws {
        let target = base.appendingPathComponent("cancelled/count.bin")
        let download = FileDownload(session: session, path: countPath, size: 1_000_003, to: target, window: 1)
        download.onDone = { _ in XCTFail("no word after a cancel") }
        download.start()
        download.cancel()
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}

/// A host that only serves folders.
private final class FolderHost {
    private let queue = DispatchQueue(label: "test.folder-host")
    private let listener: SessionListener
    private let ready = DispatchSemaphore(value: 0)
    private let key: PaperboatSecurity.PreSharedKey
    private var connections: [(PaperboatConnection, FolderServer?)] = []

    init(roots: [URL], key: PaperboatSecurity.PreSharedKey) {
        self.key = key
        listener = SessionListener(port: 0, service: nil, queue: queue)
        listener.onReady = { [weak self] _ in self?.ready.signal() }
        listener.onConnection = { [weak self] nw in
            guard let self else { return }
            let connection = PaperboatConnection(nw, queue: self.queue)
            let setup = FolderServer.Setup(roots: roots, places: { [] }, trash: { _ in }, log: { _ in })
            let server = FolderServer(setup, connection: connection)
            connection.onFrame = { kind, data in
                guard kind == .control, let message = try? JSONDecoder().decode(ClientMessage.self, from: data) else { return }
                switch message {
                case .hello(let hello):
                    var welcome = Welcome(version: Paperboat.protocolVersion, hostName: "Folder Host", screenRecording: true,
                                          accessibility: true)
                    welcome.folders = hello.folders
                    connection.send(HostMessage.welcome(welcome))
                case .folders(let request):
                    server.handle(request)
                default:
                    break
                }
            }
            self.connections.append((connection, server))
            connection.start()
        }
    }

    func start() -> Bool {
        queue.sync { listener.start(keys: [key]) }
        return ready.wait(timeout: .now() + 5) == .success
    }

    var port: UInt16 { queue.sync { listener.port } }

    func stop() {
        queue.sync {
            listener.stop()
            connections.forEach { $0.0.cancel() }
        }
    }
}
