import AppKit
import SwiftUI

/// Let the field editor give the input method first use of Return and
/// the arrows. Watching key events at the window would take those away.
struct PickerSearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    let move: (MoveCommandDirection) -> Bool
    let open: () -> Void
    let deselect: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.search = self
        // A new list or a click on Clear can reach us during composition.
        let editor = field.currentEditor() as? NSTextView
        guard editor?.hasMarkedText() != true else { return }
        if (editor?.string ?? field.stringValue) != text { field.stringValue = text }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var search: PickerSearchField

        init(_ search: PickerSearchField) { self.search = search }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            search.deselect()
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true else { return }
            search.text = editor?.string ?? field.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            search.deselect()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText(),
                  NSEvent.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                search.open()
            case #selector(NSResponder.moveUp(_:)): return search.move(.up)
            case #selector(NSResponder.moveDown(_:)): return search.move(.down)
            case #selector(NSResponder.moveLeft(_:)): return search.move(.left)
            case #selector(NSResponder.moveRight(_:)): return search.move(.right)
            case #selector(NSResponder.cancelOperation(_:)):
                search.deselect()
                guard !search.text.isEmpty else { return false }
                search.text = ""
            default:
                return false
            }
            return true
        }
    }
}
