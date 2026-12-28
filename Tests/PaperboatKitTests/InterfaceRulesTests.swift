import Foundation
import Testing

/// What the interface goes without, found in the sources before anyone sees it.
struct InterfaceRulesTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// No bubble with an arrow opens from a button. The share sheet on an
    /// iPad is the system's own and needs a place to come from
    /// (`popoverPresentationController`).
    @Test func noPopovers() throws {
        var found: [String] = []
        for folder in ["Sources", "iOS/Paperboat", "iOS/Shared", "iOS/Watch", "iOS/Widgets"] {
            let files = FileManager.default.enumerator(at: Self.root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "swift" else { continue }
                let text = try String(contentsOf: file, encoding: .utf8)
                for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                    where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                        && [".popover(", "NSPopover(", ".popoverTip(", "modalPresentationStyle = .popover"].contains(where: line.contains) {
                    found.append("\(file.lastPathComponent):\(number + 1)")
                }
            }
        }
        #expect(found.isEmpty, "popovers: \(found.joined(separator: ", "))")
    }
}
