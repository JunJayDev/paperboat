import AppKit
import PaperboatKit

/// Where the files a client sends end up: in Downloads, under names not yet
/// taken there, marked as downloaded from elsewhere (so that Gatekeeper
/// checks an app among them, as it would one sent by AirDrop).
enum FileReceiver {
    static func make() -> FileIntake {
        // Files sent into a folder (FolderService) go there; the rest to Downloads.
        FileIntake(label: "paperboat.files", destination: { FolderService.destination(of: $0) ?? downloads }, finish: markDownloaded)
    }

    static var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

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
