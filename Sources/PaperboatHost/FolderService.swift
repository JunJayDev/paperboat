import AppKit
import PaperboatKit

/// This Mac's folders for the devices that asked (`Hello.folders`): a
/// `FolderServer` for each of their sessions, over the home folder and the
/// disks under /Volumes.
enum FolderService {
    /// Only the home folder and the disks mounted under /Volumes.
    static let roots = [FileManager.default.homeDirectoryForCurrentUser, URL(fileURLWithPath: "/Volumes", isDirectory: true)]
    static let access = FolderAccess(roots: roots)

    private struct Entry {
        weak var session: Session?
        let server: FolderServer
        let connection: PaperboatConnection
    }
    private static let lock = NSLock()
    private static var entries: [ObjectIdentifier: Entry] = [:]

    /// Called once the session's welcome says it serves folders.
    static func open(for session: Session, connection: PaperboatConnection) {
        let setup = FolderServer.Setup(roots: roots, disks: URL(fileURLWithPath: "/Volumes"), places: places, trash: { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }, log: { Log.info($0) })
        let server = FolderServer(setup, connection: connection)
        lock.withLock {
            // Sessions that ended since.
            entries = entries.filter { $0.value.session != nil && !$0.value.connection.isClosed }
            entries[ObjectIdentifier(session)] = Entry(session: session, server: server, connection: connection)
        }
    }

    /// The session's server, if its client asked for folders.
    static func server(for session: Session) -> FolderServer? {
        lock.withLock {
            guard let entry = entries[ObjectIdentifier(session)], entry.session === session else { return nil }
            return entry.server
        }
    }

    /// Where files sent into a folder go: that folder, checked again, or nil
    /// (Downloads) for a drop that names none.
    static func destination(of drop: FileDrop) -> URL? {
        guard drop.folder != nil else { return nil }
        return FolderServer.destination(of: drop, access: access)
    }

    /// The home folder, the folders in it that Finder's sidebar lists, and
    /// the disks mounted under /Volumes, in Finder's names.
    static func places() -> [FolderPlace] {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        var places = [FolderPlace(kind: .home, name: NSUserName(), path: FolderAccess.real(home.path) ?? home.path)]
        let standard: [(FolderPlace.Kind, FileManager.SearchPathDirectory)] = [
            (.desktop, .desktopDirectory), (.documents, .documentDirectory), (.downloads, .downloadsDirectory),
            (.movies, .moviesDirectory), (.music, .musicDirectory), (.pictures, .picturesDirectory),
        ]
        for (kind, directory) in standard {
            guard let url = files.urls(for: directory, in: .userDomainMask).first,
                  let real = FolderAccess.real(url.path) else { continue }
            places.append(FolderPlace(kind: kind, name: files.displayName(atPath: real), path: real))
        }
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey, .volumeIsLocalKey]
        for volume in files.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [] {
            // The startup disk is "/", and its name in /Volumes a link to it.
            guard volume.path.hasPrefix("/Volumes/"), let real = FolderAccess.real(volume.path), access.root(of: real) != nil else { continue }
            let values = try? volume.resourceValues(forKeys: Set(keys))
            places.append(FolderPlace(kind: values?.volumeIsLocal == false ? .network : .volume,
                                      name: values?.volumeLocalizedName ?? volume.lastPathComponent, path: real))
        }
        return places
    }
}
