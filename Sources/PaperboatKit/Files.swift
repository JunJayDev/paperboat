import Foundation

/// Files dropped on a window on the client, for the host to save and to drop
/// on the same spot of the same window there.
///
/// The client sends this first, then each file's bytes in order, in `.file`
/// frames (`FileChunkHeader`), and only to a host whose `Welcome.files` is
/// true. The host answers with `HostMessage.filesDropped` once the files are
/// in and the drop is done.
public struct FileDrop: Codable, Equatable {
    public struct File: Codable, Equatable {
        public var name: String
        public var size: Int

        public init(name: String, size: Int) {
            self.name = name
            self.size = size
        }
    }

    public var id: UInt32
    /// Where the files were let go, in stage points.
    public var x: Double
    public var y: Double
    public var files: [File]
    /// True: the files are only saved (in the host's Downloads folder), not
    /// dropped anywhere; `x` and `y` mean nothing. Only to a host whose
    /// `Welcome.sendsFiles` is true: an older one would drop them.
    public var saveOnly: Bool?
    /// The folder on the host the files go into instead of Downloads, in a
    /// `FolderRequest.upload` (Folders.swift); the host checks it as any
    /// path a client names.
    public var folder: String?

    public init(id: UInt32, x: Double, y: Double, files: [File], saveOnly: Bool? = nil) {
        self.id = id
        self.x = x
        self.y = y
        self.files = files
        self.saveOnly = saveOnly
    }

    /// The most one drop may carry.
    public static let limit = 4 << 30
    /// The most files in one drop.
    public static let maxFiles = 500

    public var totalSize: Int { files.reduce(0) { $0 + $1.size } }

    /// A file name that stays a file name in a folder: no folders in it, no
    /// leading dot, nothing a file system refuses; "File" when nothing is left.
    public static func safeName(_ name: String) -> String {
        let last = name.split(separator: "/").last.map(String.init) ?? name
        var cleaned = String(last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != ":" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        // A file system takes 255 bytes of a name; room is left for the
        // " 2" of a name already taken.
        if cleaned.utf8.count > 240 {
            var ext = (cleaned as NSString).pathExtension
            if ext.utf8.count > 16 { ext = "" }
            var stem = ext.isEmpty ? cleaned : (cleaned as NSString).deletingPathExtension
            while stem.utf8.count > 200 { stem.removeLast() }
            cleaned = stem + (ext.isEmpty ? "" : "." + ext)
        }
        return cleaned.isEmpty ? "File" : cleaned
    }
}

/// What starts a `.file` frame: which drop and which of its files the bytes
/// belong to, and where in that file they go. 14 bytes, big-endian.
public struct FileChunkHeader: Equatable {
    public var drop: UInt32
    public var file: UInt16
    public var offset: UInt64

    public init(drop: UInt32, file: UInt16, offset: UInt64) {
        self.drop = drop
        self.file = file
        self.offset = offset
    }

    public static let size = 14
    /// Bytes in one frame: small enough not to hold up the input and the
    /// sound that share the connection.
    public static let chunk = 128 << 10

    public func encoded(with bytes: Data) -> Data {
        var data = Data(capacity: Self.size + bytes.count)
        var drop = self.drop.bigEndian, file = self.file.bigEndian, offset = self.offset.bigEndian
        withUnsafeBytes(of: &drop) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &file) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &offset) { data.append(contentsOf: $0) }
        data.append(bytes)
        return data
    }

    public static func decode(_ data: Data) -> (FileChunkHeader, Data)? {
        guard data.count >= size else { return nil }
        let start = data.startIndex
        func read<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
            var value = T.zero
            withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: data[(start + at)..<(start + at + MemoryLayout<T>.size)]) }
            return T(bigEndian: value)
        }
        let header = FileChunkHeader(drop: read(0, UInt32.self), file: read(4, UInt16.self), offset: read(6, UInt64.self))
        return (header, data.subdata(in: (start + size)..<data.endIndex))
    }
}

/// Files the client's user copied on the host (in Finder, with Copy), which
/// the client may fetch with `fetchCopiedFiles`. Folders are left out.
/// `files` empty: what is copied there now is not files.
public struct CopiedFiles: Codable, Equatable {
    public var id: UInt32
    public var files: [FileDrop.File]

    public init(id: UInt32, files: [FileDrop.File]) {
        self.id = id
        self.files = files
    }

    public var totalSize: Int { files.reduce(0) { $0 + $1.size } }
    /// Within what one transfer may carry (`FileDrop.limit`, `maxFiles`).
    public var fits: Bool { files.count <= FileDrop.maxFiles && totalSize <= FileDrop.limit }
}

/// How a drop went on the host.
public struct FileDropResult: Codable, Equatable {
    public var id: UInt32
    /// The files are saved (in the host's Downloads folder).
    public var saved: Bool
    /// The window under the spot took them.
    public var taken: Bool

    public init(id: UInt32, saved: Bool, taken: Bool) {
        self.id = id
        self.saved = saved
        self.taken = taken
    }
}
