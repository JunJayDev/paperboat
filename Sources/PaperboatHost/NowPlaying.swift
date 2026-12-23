import Foundation
import PaperboatKit

/// What the Mac's own Now Playing shows (Control Center's, whatever app it
/// is), for a client that draws Play or Pause. Since macOS 15.4 only
/// Apple's own programs may read it, so `osascript` does: about a tenth of
/// a second, and only when asked. Where that stops working the answer says
/// that it is not known.
enum NowPlayingReader {
    private static let queue = DispatchQueue(label: "paperboat.now-playing", qos: .userInitiated)
    // On the queue.
    private static var last: (playing: NowPlaying, at: Double)?

    private static let script = """
    ObjC.import('Foundation');
    $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
    const request = $.NSClassFromString('MRNowPlayingRequest'), out = {};
    try { const playing = request.localIsPlaying; if (typeof playing === 'boolean') out.playing = playing; } catch (e) {}
    try {
      const info = request.localNowPlayingItem.nowPlayingInfo;
      for (const [key, name] of [['title', 'Title'], ['artist', 'Artist']]) {
        const value = ObjC.unwrap(info.valueForKey('kMRMediaRemoteNowPlayingInfo' + name));
        if (typeof value === 'string' && value !== '') out[key] = value;
      }
    } catch (e) {}
    JSON.stringify(out);
    """

    /// Any queue; `done` is called on another.
    static func read(_ done: @escaping (NowPlaying) -> Void) {
        queue.async {
            // Two devices asking at once: one look is enough.
            if let last, uptime() - last.at < 0.2 { return done(last.playing) }
            let playing = run()
            last = (playing, uptime())
            done(playing)
        }
    }

    private static func run() -> NowPlaying {
        let unknown = NowPlaying(playing: nil)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            Log.error("sound: osascript did not start: \(error)")
            return unknown
        }
        let limit = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: limit)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        limit.cancel()
        guard var playing = try? JSONDecoder().decode(NowPlaying.self, from: data) else { return unknown }
        // A web page can put anything there: only as much as a watch shows.
        playing.title = playing.title.map { String($0.prefix(200)) }
        playing.artist = playing.artist.map { String($0.prefix(200)) }
        return playing
    }
}
