import Foundation

// The Mac's folders on a device: browsing them, reading a file a piece at a
// time (to play it as it comes, or to keep a copy), small pictures of
// pictures and films, and a few changes to them.
//
// A client whose `Hello.folders` is true sends `ClientMessage.folders`, and
// only to a host whose `Welcome.folders` is true; the host answers with
// `HostMessage.folders`, and the bytes of a read in a `.file` frame of their
// own (`FileRead.frameMark`). Files sent into a folder are a `FileDrop` with
// `folder` set, whose bytes follow as any drop's do.

/// One of the Mac's places to start from: the home folder and the folders
/// in it that Finder's sidebar lists, and the disks mounted on the Mac.
public struct FolderPlace: Codable, Equatable, Hashable, Identifiable {
    public enum Kind: String, Codable {
        case home, desktop, documents, downloads, movies, music, pictures
        /// A disk mounted under /Volumes: an external one, or one of the Mac's own.
        case volume
        /// A network share mounted under /Volumes.
        case network
    }

    public var kind: Kind
    /// As the Mac's Finder names it.
    public var name: String
    public var path: String

    public var id: String { path }

    public init(kind: Kind, name: String, path: String) {
        self.kind = kind
        self.name = name
        self.path = path
    }
}

/// One item of a folder on the Mac.
public struct FolderEntry: Codable, Equatable, Hashable, Identifiable {
    public var name: String
    public var path: String
    /// A folder to open; a package (an app, a bundle) is a file here.
    public var isFolder: Bool
    /// In bytes; nil for a folder or a package.
    public var size: Int?
    public var modified: Date?
    /// Its uniform type identifier, as the Mac knows it.
    public var type: String?

    public var id: String { path }

    public init(name: String, path: String, isFolder: Bool, size: Int?, modified: Date?, type: String?) {
        self.name = name
        self.path = path
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
        self.type = type
    }
}

/// Why the Mac could not do what was asked.
public enum FolderFailure: String, Codable, Equatable, Error {
    /// Outside the folders Paperboat may open: the home folder and the
    /// disks under /Volumes.
    case notAllowed
    case notFound
    /// macOS keeps Paperboat Host out (a folder it has not been allowed
    /// into yet, or one without permission).
    case noAccess
    case notAFolder
    /// Another item already has that name.
    case nameTaken
    case badName
    /// One of the Mac's places, which stay where they are.
    case protected
    case failed
}

/// What a folder holds, as the answer to `FolderRequest.list`.
public struct FolderListing: Codable, Equatable {
    public var path: String
    /// As the Mac's Finder names the folder.
    public var name: String
    public var entries: [FolderEntry]
    /// Set when the folder could not be read; `entries` is empty then.
    public var failure: FolderFailure?
    /// Items left out past `FolderListing.maxEntries`.
    public var leftOut: Int?

    /// The most items one listing carries.
    public static let maxEntries = 10_000

    public init(path: String, name: String, entries: [FolderEntry], failure: FolderFailure? = nil, leftOut: Int? = nil) {
        self.path = path
        self.name = name
        self.entries = entries
        self.failure = failure
        self.leftOut = leftOut
    }
}

/// A piece of a file: `length` bytes from `offset`. The host answers with
/// one `.file` frame whose header has `drop` = `id`, `file` = `frameMark`
/// and the offset, carrying the bytes (fewer than asked at the end of the
/// file, none past it), or with `FolderReply.readFailed`.
public struct FileRead: Codable, Equatable {
    public var id: UInt32
    public var path: String
    public var offset: Int
    public var length: Int

    /// Bytes in one read: one frame, which does not hold up the input and
    /// the pictures that share the connection for long.
    public static let maxLength = FileChunkHeader.chunk
    /// `FileChunkHeader.file` of a read's frame: no drop has that many files.
    public static let frameMark = UInt16.max

    public init(id: UInt32, path: String, offset: Int, length: Int) {
        self.id = id
        self.path = path
        self.offset = offset
        self.length = length
    }

    /// The bytes a read gets of a file of `size` bytes: from `offset`, no
    /// more than asked and no more than `maxLength`, nothing past the end.
    /// Nil for a read that makes no sense (negative, or starting past the end).
    public static func span(offset: Int, length: Int, size: Int) -> Range<Int>? {
        guard offset >= 0, length >= 0, size >= 0, offset <= size else { return nil }
        let count = min(length, maxLength, size - offset)
        return offset..<(offset + count)
    }
}

/// Small pictures for the rows in sight. A new request takes the place of
/// what is still waiting of the one before: the rows in sight have changed.
public struct ThumbnailRequest: Codable, Equatable {
    public var paths: [String]
    /// Pixels on the longer side.
    public var side: Int

    public static let maxPaths = 80
    public static let sides = 32...512

    public init(paths: [String], side: Int) {
        self.paths = paths
        self.side = side
    }
}

public struct FolderThumbnail: Codable, Equatable {
    public var path: String
    /// Nil: the Mac has no picture for it.
    public var jpeg: Data?

    public init(path: String, jpeg: Data?) {
        self.path = path
        self.jpeg = jpeg
    }
}

/// A change to the Mac's files.
public struct FolderAction: Codable, Equatable {
    public enum Kind: Codable, Equatable {
        /// A new folder in `folder`, named `name`, or `name 2` and so on
        /// when that is taken, as Finder names one.
        case newFolder(folder: String, name: String)
        case rename(path: String, name: String)
        /// Into the Mac's Trash, never deleted.
        case trash(paths: [String])
    }

    public var id: UInt32
    public var kind: Kind

    public init(id: UInt32, kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

public struct FolderActionResult: Codable, Equatable {
    public var id: UInt32
    /// Nil: done.
    public var failure: FolderFailure?
    /// Where the new or renamed item is now.
    public var path: String?

    public init(id: UInt32, failure: FolderFailure?, path: String? = nil) {
        self.id = id
        self.failure = failure
        self.path = path
    }
}

public enum FolderRequest: Codable, Equatable {
    /// The places to start from; answered with `places`.
    case places
    /// Answered with `listing`.
    case list(path: String)
    case read(FileRead)
    case thumbnails(ThumbnailRequest)
    /// Answered with `actionDone`.
    case action(FolderAction)
    /// Files sent into `FileDrop.folder`; their bytes follow in `.file`
    /// frames, and the host answers with `HostMessage.filesDropped`.
    case upload(FileDrop)
}

public enum FolderReply: Codable, Equatable {
    case places([FolderPlace])
    case listing(FolderListing)
    case readFailed(id: UInt32, failure: FolderFailure)
    case thumbnail(FolderThumbnail)
    case actionDone(FolderActionResult)
}

/// Names of items on the Mac.
public enum FolderNames {
    /// Whether `name` can name an item in a folder as it is: no folders in
    /// it, not hidden, nothing a file system refuses.
    public static func valid(_ name: String) -> Bool {
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), name.utf8.count <= 255 else { return false }
        return !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

// MARK: - Keeping a folder offline

/// What one pass of keeping a folder offline does: which of the Mac's files
/// to fetch (new, changed, or gone from the device) and which kept copies to
/// remove (gone from the Mac). From the Mac to the device only; files the
/// device's user put in the folder themselves are left alone.
public struct OfflinePlan: Equatable {
    /// A file in the kept folder, by its path inside it ("Notes.txt",
    /// "Trip/Beach.jpg").
    public struct File: Codable, Equatable, Hashable {
        public var path: String
        public var size: Int
        public var modified: Date?

        public init(path: String, size: Int, modified: Date?) {
            self.path = path
            self.size = size
            self.modified = modified
        }

        /// The same file as on the Mac when it was fetched.
        public func same(as other: File) -> Bool {
            guard path == other.path, size == other.size else { return false }
            switch (modified, other.modified) {
            case (nil, nil): return true
            case (let a?, let b?): return abs(a.timeIntervalSince(b)) < 0.001
            default: return false
            }
        }
    }

    public var fetch: [File]
    /// Paths inside the kept folder.
    public var remove: [String]
    /// The bytes of every file on the Mac's side.
    public var total: Int

    /// A kept folder holds at most this much.
    public static let limit = 2 << 30

    /// `mac`: the files on the Mac now. `kept`: those fetched before, as the
    /// Mac had them then. `present`: the paths there are files at on the
    /// device now.
    public static func make(mac: [File], kept: [File], present: Set<String>) -> OfflinePlan {
        let before = Dictionary(kept.map { ($0.path, $0) }, uniquingKeysWith: { _, last in last })
        let now = Set(mac.map(\.path))
        let fetch = mac.filter { file in
            guard present.contains(file.path), let old = before[file.path] else { return true }
            return !old.same(as: file)
        }
        let remove = kept.map(\.path).filter { !now.contains($0) }.sorted()
        return OfflinePlan(fetch: fetch, remove: remove, total: mac.reduce(0) { $0 + $1.size })
    }

    public var tooLarge: Bool { total > Self.limit }
}
