import Foundation
import Network
import PaperboatKit
import XCTest

/// The Mac's folders on a device: which paths a client may name, how much a
/// read gets, the names new items get, what keeping a folder offline does,
/// and the messages. Everything on made-up files in a temporary folder.
final class FolderTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var volumes: URL!
    private var outside: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("FolderTests-\(UUID().uuidString)", isDirectory: true)
        home = base.appendingPathComponent("Users/ada", isDirectory: true)
        volumes = base.appendingPathComponent("Volumes", isDirectory: true)
        outside = base.appendingPathComponent("Elsewhere", isDirectory: true)
        for folder in [home!, volumes!, outside!, home.appendingPathComponent("Documents"), volumes.appendingPathComponent("Disk")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("made-up".utf8).write(to: home.appendingPathComponent("Documents/note.txt"))
        try Data("made-up secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try Data("hidden".utf8).write(to: home.appendingPathComponent(".hidden.txt"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: base)
    }

    private var access: FolderAccess { FolderAccess(roots: [home, volumes]) }

    private func real(_ url: URL) -> String { FolderAccess.real(url.path)! }

    // MARK: Paths

    func testPathsInsideTheRootsAreTakenAsTheyReallyAre() throws {
        // The temporary folder is under /var, a link to /private/var.
        XCTAssertEqual(try access.resolve(home.path).get(), real(home))
        XCTAssertEqual(try access.resolve(home.appendingPathComponent("Documents/note.txt").path).get(),
                       real(home.appendingPathComponent("Documents/note.txt")))
        XCTAssertEqual(try access.resolve(volumes.appendingPathComponent("Disk").path).get(), real(volumes.appendingPathComponent("Disk")))
        // Inside after `..`: still inside.
        XCTAssertEqual(try access.resolve(home.path + "/Documents/../Documents/./note.txt").get(),
                       real(home.appendingPathComponent("Documents/note.txt")))
    }

    func testEscapesAreRefused() {
        XCTAssertEqual(access.resolve(home.path + "/../../Elsewhere/secret.txt"), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(home.path + "/Documents/../../../Elsewhere"), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(outside.appendingPathComponent("secret.txt").path), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(base.path), .failure(.notAllowed))
        XCTAssertEqual(access.resolve("/"), .failure(.notAllowed))
        XCTAssertEqual(access.resolve("/etc/hosts"), .failure(.notAllowed))
        // Not a path at all.
        XCTAssertEqual(access.resolve("Documents/note.txt"), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(""), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(home.path + "/Documents/note.txt\u{0}.jpg"), .failure(.notAllowed))
    }

    func testHiddenItemsAreRefused() {
        XCTAssertEqual(access.resolve(home.appendingPathComponent(".hidden.txt").path), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(home.appendingPathComponent(".ssh/id_ed25519").path), .failure(.notAllowed))
    }

    func testLinksAreFollowedBeforeTheyAreChecked() throws {
        let files = FileManager.default
        // Out of the roots: refused, the file behind it and anything under it.
        try files.createSymbolicLink(at: home.appendingPathComponent("Documents/Out"), withDestinationURL: outside)
        XCTAssertEqual(access.resolve(home.appendingPathComponent("Documents/Out").path), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(home.appendingPathComponent("Documents/Out/secret.txt").path), .failure(.notAllowed))
        // A relative link climbing out.
        try files.createSymbolicLink(atPath: home.appendingPathComponent("Up").path, withDestinationPath: "../../Elsewhere/secret.txt")
        XCTAssertEqual(access.resolve(home.appendingPathComponent("Up").path), .failure(.notAllowed))
        // As the startup disk's name in /Volumes is a link to "/".
        try files.createSymbolicLink(atPath: volumes.appendingPathComponent("Macintosh HD").path, withDestinationPath: "/")
        XCTAssertEqual(access.resolve(volumes.appendingPathComponent("Macintosh HD").path), .failure(.notAllowed))
        XCTAssertEqual(access.resolve(volumes.appendingPathComponent("Macintosh HD/etc/hosts").path), .failure(.notAllowed))
        // From one root into the other: allowed, as the real path.
        try files.createSymbolicLink(at: home.appendingPathComponent("Disk"), withDestinationURL: volumes.appendingPathComponent("Disk"))
        XCTAssertEqual(try access.resolve(home.appendingPathComponent("Disk").path).get(), real(volumes.appendingPathComponent("Disk")))
    }

    func testWhatIsNotThereIsSaidSoOnlyInsideTheRoots() {
        XCTAssertEqual(access.resolve(home.appendingPathComponent("Documents/gone.txt").path), .failure(.notFound))
        XCTAssertEqual(access.resolve(outside.appendingPathComponent("gone.txt").path), .failure(.notAllowed))
    }

    func testNames() {
        for name in ["Report.pdf", "照片", "a b", "untitled folder"] { XCTAssertTrue(FolderNames.valid(name), name) }
        for name in ["", ".hidden", "a/b", "a:b", " lead", "trail ", "new\nline", String(repeating: "x", count: 256)] {
            XCTAssertFalse(FolderNames.valid(name), name)
        }
    }

    // MARK: Reads

    func testAReadGetsNoMoreThanThereIsOrThanOnePiece() {
        XCTAssertEqual(FileRead.span(offset: 0, length: 100, size: 1000), 0..<100)
        XCTAssertEqual(FileRead.span(offset: 950, length: 100, size: 1000), 950..<1000)
        XCTAssertEqual(FileRead.span(offset: 1000, length: 100, size: 1000), 1000..<1000)
        XCTAssertEqual(FileRead.span(offset: 0, length: 10 << 20, size: 50 << 20), 0..<FileRead.maxLength)
        XCTAssertEqual(FileRead.span(offset: 0, length: 0, size: 10), 0..<0)
        XCTAssertNil(FileRead.span(offset: 1001, length: 1, size: 1000))
        XCTAssertNil(FileRead.span(offset: -1, length: 10, size: 1000))
        XCTAssertNil(FileRead.span(offset: 0, length: -10, size: 1000))
        XCTAssertNil(FileRead.span(offset: Int.max, length: Int.max, size: 1000))
    }

    // MARK: The server's changes

    private func server(trashed: @escaping (URL) -> Void = { _ in }) -> FolderServer {
        let places = [FolderPlace(kind: .home, name: "ada", path: real(home)),
                      FolderPlace(kind: .documents, name: "Documents", path: real(home.appendingPathComponent("Documents")))]
        let setup = FolderServer.Setup(roots: [home, volumes], disks: volumes, places: { places }, trash: trashed, log: { _ in })
        // Never started: nothing here sends.
        let connection = PaperboatConnection(NWConnection(host: "127.0.0.1", port: 9, using: .tcp), queue: DispatchQueue(label: "test"))
        return FolderServer(setup, connection: connection)
    }

    func testNewFoldersTakeTheNextFreeNameAsFinderGivesThem() throws {
        let server = server()
        let documents = home.appendingPathComponent("Documents").path
        let first = server.act(FolderAction(id: 1, kind: .newFolder(folder: documents, name: "untitled folder")))
        let second = server.act(FolderAction(id: 2, kind: .newFolder(folder: documents, name: "untitled folder")))
        XCTAssertNil(first.failure)
        XCTAssertEqual(first.path.map { ($0 as NSString).lastPathComponent }, "untitled folder")
        XCTAssertEqual(second.path.map { ($0 as NSString).lastPathComponent }, "untitled folder 2")
        XCTAssertEqual(server.act(FolderAction(id: 3, kind: .newFolder(folder: documents, name: "../x"))).failure, .badName)
        XCTAssertEqual(server.act(FolderAction(id: 4, kind: .newFolder(folder: outside.path, name: "x"))).failure, .notAllowed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("x").path))
    }

    func testTheUniqueNameRule() throws {
        let folder = home.appendingPathComponent("Documents")
        try Data().write(to: folder.appendingPathComponent("photo.jpg"))
        try Data().write(to: folder.appendingPathComponent("photo 2.jpg"))
        XCTAssertEqual(FileIntake.unused("photo.jpg", in: folder).lastPathComponent, "photo 3.jpg")
        XCTAssertEqual(FileIntake.unused("PHOTO.jpg", in: folder).lastPathComponent, "PHOTO 3.jpg")
        XCTAssertEqual(FileIntake.unused("new.jpg", in: folder).lastPathComponent, "new.jpg")
        XCTAssertEqual(FileIntake.unused("new.jpg", in: folder, also: [folder.appendingPathComponent("new.jpg")]).lastPathComponent,
                       "new 2.jpg")
        XCTAssertEqual(FileIntake.unused("README", in: folder, also: [folder.appendingPathComponent("readme")]).lastPathComponent,
                       "README 2")
    }

    func testRenamingKeepsToTheFolderAndRefusesTakenNames() throws {
        let server = server()
        let documents = home.appendingPathComponent("Documents")
        try Data("b".utf8).write(to: documents.appendingPathComponent("other.txt"))
        let note = documents.appendingPathComponent("note.txt").path
        XCTAssertEqual(server.act(FolderAction(id: 1, kind: .rename(path: note, name: "other.txt"))).failure, .nameTaken)
        XCTAssertEqual(server.act(FolderAction(id: 2, kind: .rename(path: note, name: "../../escape.txt"))).failure, .badName)
        let renamed = server.act(FolderAction(id: 3, kind: .rename(path: note, name: "Note.txt")))
        XCTAssertNil(renamed.failure)
        XCTAssertEqual(renamed.path.map { ($0 as NSString).lastPathComponent }, "Note.txt")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: documents.path).sorted(), ["Note.txt", "other.txt"])
        // The places stay.
        XCTAssertEqual(server.act(FolderAction(id: 4, kind: .rename(path: documents.path, name: "Docs"))).failure, .protected)
        XCTAssertEqual(server.act(FolderAction(id: 5, kind: .rename(path: home.path, name: "bob"))).failure, .protected)
    }

    func testTheTrashTakesOnlyWhatMayBeTaken() throws {
        var trashed: [String] = []
        let server = server { trashed.append($0.lastPathComponent) }
        let note = home.appendingPathComponent("Documents/note.txt").path
        try FileManager.default.createDirectory(at: volumes.appendingPathComponent("Disk/Old"), withIntermediateDirectories: true)
        let result = server.act(FolderAction(id: 1, kind: .trash(paths: [note, volumes.appendingPathComponent("Disk/Old").path])))
        XCTAssertNil(result.failure)
        XCTAssertEqual(trashed, ["note.txt", "Old"])
        XCTAssertEqual(server.act(FolderAction(id: 2, kind: .trash(paths: [outside.appendingPathComponent("secret.txt").path]))).failure,
                       .notAllowed)
        // A disk itself, the home folder and a place stay.
        for place: URL in [volumes.appendingPathComponent("Disk"), home, home.appendingPathComponent("Documents")] {
            XCTAssertEqual(server.act(FolderAction(id: 3, kind: .trash(paths: [place.path]))).failure, .protected, place.path)
        }
        XCTAssertEqual(trashed.count, 2)
    }

    func testUploadsGoOnlyIntoFoldersAClientMayHave() throws {
        let server = server()
        var drop = FileDrop(id: 9, x: 0, y: 0, files: [.init(name: "a.jpg", size: 3)])
        XCTAssertNil(server.checkUpload(drop), "no folder")
        drop.folder = outside.path
        XCTAssertNil(server.checkUpload(drop))
        drop.folder = home.appendingPathComponent("Documents/note.txt").path
        XCTAssertNil(server.checkUpload(drop), "a file")
        drop.folder = home.path + "/Documents/../Documents"
        let checked = try XCTUnwrap(server.checkUpload(drop))
        XCTAssertEqual(checked.folder, real(home.appendingPathComponent("Documents")))
        XCTAssertEqual(checked.saveOnly, true)
        XCTAssertEqual(FolderServer.destination(of: checked, access: access)?.path, real(home.appendingPathComponent("Documents")))
        drop.folder = outside.path
        XCTAssertNil(FolderServer.destination(of: drop, access: access))
    }

    func testListingsLeaveHiddenItemsOutAndShowLinksAsWhatTheyPointTo() throws {
        let server = server()
        let documents = home.appendingPathComponent("Documents")
        try FileManager.default.createSymbolicLink(at: documents.appendingPathComponent("Out"), withDestinationURL: outside)
        try Data(count: 1234).write(to: documents.appendingPathComponent("data.bin"))
        let listing = server.list(documents.path)
        XCTAssertNil(listing.failure)
        XCTAssertEqual(listing.path, documents.path)
        XCTAssertEqual(listing.entries.map(\.name).sorted(), ["Out", "data.bin", "note.txt"])
        XCTAssertEqual(listing.entries.first { $0.name == "data.bin" }?.size, 1234)
        XCTAssertEqual(listing.entries.first { $0.name == "Out" }?.isFolder, true)
        // Listed, and refused when opened.
        let out = try XCTUnwrap(listing.entries.first { $0.name == "Out" })
        XCTAssertEqual(server.list(out.path).failure, .notAllowed)
        XCTAssertEqual(server.list(home.path).entries.map(\.name), ["Documents"])
        XCTAssertEqual(server.list(outside.path).failure, .notAllowed)
        XCTAssertEqual(server.list(documents.appendingPathComponent("note.txt").path).failure, .notAFolder)
    }

    /// A link is renamed and removed itself, as in Finder; what it points
    /// to stays, wherever that is.
    func testALinkIsRenamedAndRemovedItself() throws {
        var trashed: [String] = []
        let server = server { trashed.append($0.path) }
        let files = FileManager.default
        let documents = home.appendingPathComponent("Documents")
        let folder = real(documents)
        let note = documents.appendingPathComponent("note.txt")
        try files.createSymbolicLink(at: documents.appendingPathComponent("Link"), withDestinationURL: note)
        try files.createSymbolicLink(at: documents.appendingPathComponent("Out"), withDestinationURL: outside)

        // Its own name, another link's and the one it points to are told apart.
        func rename(_ from: String, _ to: String) -> FolderActionResult {
            server.act(FolderAction(id: 1, kind: .rename(path: documents.appendingPathComponent(from).path, name: to)))
        }
        XCTAssertEqual(rename("Link", "note.txt").failure, .nameTaken)
        XCTAssertEqual(rename("note.txt", "Link").failure, .nameTaken)
        XCTAssertEqual(rename("Link", "Out").failure, .nameTaken)
        XCTAssertEqual(rename("Link", "Shortcut").path, folder + "/Shortcut")
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: folder + "/Shortcut"), note.path)
        XCTAssertTrue(files.fileExists(atPath: note.path))

        let result = server.act(FolderAction(id: 2, kind: .trash(paths: ["Shortcut", "Out"].map { documents.appendingPathComponent($0).path })))
        XCTAssertNil(result.failure)
        XCTAssertEqual(trashed, [folder + "/Shortcut", folder + "/Out"])
        // Through a link out of the roots, nothing.
        XCTAssertEqual(server.act(FolderAction(id: 3, kind: .trash(paths: [documents.appendingPathComponent("Out/secret.txt").path]))).failure, .notAllowed)
    }

    // MARK: Keeping a folder offline

    func testTheOfflinePlan() {
        let day = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let later = day.addingTimeInterval(60)
        let mac = [OfflinePlan.File(path: "same.txt", size: 10, modified: day),
                   OfflinePlan.File(path: "changed.txt", size: 10, modified: later),
                   OfflinePlan.File(path: "grown.txt", size: 20, modified: day),
                   OfflinePlan.File(path: "new.txt", size: 5, modified: day),
                   OfflinePlan.File(path: "Trip/beach.jpg", size: 100, modified: day),
                   OfflinePlan.File(path: "removed here.txt", size: 7, modified: day)]
        let kept = [OfflinePlan.File(path: "same.txt", size: 10, modified: day),
                    OfflinePlan.File(path: "changed.txt", size: 10, modified: day),
                    OfflinePlan.File(path: "grown.txt", size: 10, modified: day),
                    OfflinePlan.File(path: "Trip/beach.jpg", size: 100, modified: day),
                    OfflinePlan.File(path: "removed here.txt", size: 7, modified: day),
                    OfflinePlan.File(path: "gone on the Mac.txt", size: 3, modified: day),
                    OfflinePlan.File(path: "Trip/gone.jpg", size: 3, modified: day)]
        // "removed here.txt" was deleted on the device: fetched again.
        let present: Set<String> = ["same.txt", "changed.txt", "grown.txt", "Trip/beach.jpg", "gone on the Mac.txt", "Trip/gone.jpg",
                                    "mine.txt"]
        let plan = OfflinePlan.make(mac: mac, kept: kept, present: present)
        XCTAssertEqual(plan.fetch.map(\.path), ["changed.txt", "grown.txt", "new.txt", "removed here.txt"])
        // Only what was fetched before; "mine.txt", put there on the device, stays.
        XCTAssertEqual(plan.remove, ["Trip/gone.jpg", "gone on the Mac.txt"])
        XCTAssertEqual(plan.total, 152)
        XCTAssertFalse(plan.tooLarge)
        XCTAssertTrue(OfflinePlan.make(mac: [OfflinePlan.File(path: "huge", size: OfflinePlan.limit + 1, modified: nil)],
                                       kept: [], present: []).tooLarge)
        // Nothing changed: nothing to do.
        let still = OfflinePlan.make(mac: kept, kept: kept, present: Set(kept.map(\.path)))
        XCTAssertEqual(still.fetch, [])
        XCTAssertEqual(still.remove, [])
    }

    // MARK: Messages

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    func testRequestsRoundTrip() throws {
        var drop = FileDrop(id: 4, x: 0, y: 0, files: [.init(name: "a.jpg", size: 10)], saveOnly: true)
        drop.folder = "/home/ada/Pictures"
        let requests: [FolderRequest] = [
            .places, .list(path: "/home/ada"),
            .read(FileRead(id: 7, path: "/home/ada/Movies/Harbor.mp4", offset: 1 << 20, length: FileRead.maxLength)),
            .thumbnails(ThumbnailRequest(paths: ["/home/ada/Pictures/a.jpg"], side: 120)),
            .action(FolderAction(id: 1, kind: .newFolder(folder: "/home/ada", name: "untitled folder"))),
            .action(FolderAction(id: 2, kind: .rename(path: "/home/ada/a", name: "b"))),
            .action(FolderAction(id: 3, kind: .trash(paths: ["/home/ada/a", "/home/ada/b"]))),
            .upload(drop),
        ]
        for request in requests {
            guard case .folders(let back) = try roundTrip(ClientMessage.folders(request)) else { return XCTFail("\(request)") }
            XCTAssertEqual(back, request)
        }
    }

    func testRepliesRoundTrip() throws {
        let replies: [FolderReply] = [
            .places([FolderPlace(kind: .home, name: "ada", path: "/home/ada"),
                     FolderPlace(kind: .network, name: "Share", path: "/Volumes/Share")]),
            .listing(FolderListing(path: "/home/ada", name: "ada", entries: [
                FolderEntry(name: "Movies", path: "/home/ada/Movies", isFolder: true, size: nil,
                            modified: Date(timeIntervalSinceReferenceDate: 800_000_000.25), type: "public.folder"),
                FolderEntry(name: "a.mp4", path: "/home/ada/a.mp4", isFolder: false, size: 123_456_789_012,
                            modified: nil, type: "public.mpeg-4"),
            ], leftOut: 3)),
            .listing(FolderListing(path: "/home/ada/Desktop", name: "Desktop", entries: [], failure: .noAccess)),
            .readFailed(id: 9, failure: .notAllowed),
            .thumbnail(FolderThumbnail(path: "/home/ada/a.jpg", jpeg: Data([0xFF, 0xD8, 0xFF]))),
            .thumbnail(FolderThumbnail(path: "/home/ada/b.jpg", jpeg: nil)),
            .actionDone(FolderActionResult(id: 2, failure: nil, path: "/home/ada/b")),
            .actionDone(FolderActionResult(id: 3, failure: .nameTaken)),
        ]
        for reply in replies {
            guard case .folders(let back) = try roundTrip(HostMessage.folders(reply)) else { return XCTFail("\(reply)") }
            XCTAssertEqual(back, reply)
        }
    }

    func testTheCapabilitiesAndAnOlderPeer() throws {
        var hello = Hello(version: Paperboat.protocolVersion, clientName: "iPhone")
        XCTAssertNil(try roundTrip(hello).folders)
        hello.folders = true
        XCTAssertEqual(try roundTrip(hello).folders, true)
        var welcome = Welcome(version: Paperboat.protocolVersion, hostName: "Mac", screenRecording: true, accessibility: true)
        XCTAssertNil(try roundTrip(welcome).folders)
        welcome.folders = true
        XCTAssertEqual(try roundTrip(welcome).folders, true)
        // A drop from before folders: no folder, Downloads.
        let old = Data(#"{"id":3,"x":0,"y":0,"files":[{"name":"a","size":1}],"saveOnly":true}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(FileDrop.self, from: old).folder)
        // A read's frame is told apart from a drop's by its file number.
        let frame = FileChunkHeader(drop: 7, file: FileRead.frameMark, offset: 1 << 33).encoded(with: Data([1, 2, 3]))
        let (header, bytes) = try XCTUnwrap(FileChunkHeader.decode(frame))
        XCTAssertEqual(header, FileChunkHeader(drop: 7, file: FileRead.frameMark, offset: 1 << 33))
        XCTAssertEqual(bytes, Data([1, 2, 3]))
        XCTAssertGreaterThan(Int(FileRead.frameMark), FileDrop.maxFiles)
    }
}
