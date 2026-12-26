import SwiftUI
import UIKit

/// Keep insertion, selection and marked IME text in UIKit. The system paste
/// control is explicitly user-driven and targets this same text view.
@MainActor final class EditorHandle: ObservableObject {
    weak var view: UITextView?
    func focus() { view?.becomeFirstResponder() }
    func hide() { view?.resignFirstResponder() }
    func startNote() {
        guard let view else { return }
        view.becomeFirstResponder()
        view.selectedRange = NSRange(location: 0, length: 0)
        if !view.text.hasPrefix("\n") { view.insertText("\n") }
        view.selectedRange = NSRange(location: 0, length: 0)
    }
}

private final class CaptureTextView: UITextView {
    var markPaste: () -> Void = {}
    private let hint = UILabel()
    func configureHint() {
        hint.font = font
        hint.adjustsFontForContentSizeCategory = true
        hint.text = "Write it down…"
        hint.textColor = .secondaryLabel
        hint.isAccessibilityElement = false
        hint.isUserInteractionEnabled = false
        hint.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hint)
        NSLayoutConstraint.activate([
            hint.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor, constant: 13),
            hint.trailingAnchor.constraint(equalTo: frameLayoutGuide.trailingAnchor, constant: -10),
            hint.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor, constant: 11)
        ])
    }
    func updateHint() { hint.isHidden = hasText || markedTextRange != nil }

    override func paste(itemProviders: [NSItemProvider]) {
        markPaste()
        super.paste(itemProviders: itemProviders)
    }
}

struct InlineEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var editing: Bool
    let handle: EditorHandle
    let onPaste: () -> Void
    var enabled = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let v = CaptureTextView()
        v.markPaste = onPaste
        v.backgroundColor = .clear
        v.font = .preferredFont(forTextStyle: .body)
        v.adjustsFontForContentSizeCategory = true
        v.textContainerInset = UIEdgeInsets(top: 11, left: 11, bottom: 11, right: 11)
        v.textContainer.lineFragmentPadding = 0
        v.accessibilityIdentifier = "capture-text"
        v.accessibilityLabel = "Note text"
        v.accessibilityHint = "Type or paste text and links. Return adds a line."
        v.configureHint()
        v.delegate = context.coordinator
        handle.view = v
        return v
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.owner = self
        if view.markedTextRange == nil, !view.text.utf8.elementsEqual(text.utf8) {
            view.text = text
            view.selectedRange = NSRange(location: text.utf16.count, length: 0)
        }
        (view as? CaptureTextView)?.updateHint()
        if view.isEditable != enabled { view.isEditable = enabled }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let line = uiView.font?.lineHeight ?? 21
        let h = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: max(46, min(ceil(h), min(150, ceil(line * 5 + 22)))))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var owner: InlineEditor
        init(_ owner: InlineEditor) { self.owner = owner }
        func textViewDidBeginEditing(_ view: UITextView) { owner.editing = true }
        func textViewDidEndEditing(_ view: UITextView) {
            if owner.enabled && !view.text.utf8.elementsEqual(owner.text.utf8) { owner.text = view.text }
            owner.editing = false
        }
        func textViewDidChange(_ view: UITextView) {
            (view as? CaptureTextView)?.updateHint()
            guard view.markedTextRange == nil else { return }
            owner.text = view.text
            view.invalidateIntrinsicContentSize()
        }
    }
}

struct InlinePaste: UIViewRepresentable {
    let handle: EditorHandle
    let compact: Bool
    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = compact ? .iconOnly : .labelOnly
        configuration.cornerStyle = .large
        configuration.baseBackgroundColor = UIColor(JournalStyle.accent).withAlphaComponent(0.12)
        configuration.baseForegroundColor = UIColor(JournalStyle.accent)
        let control = UIPasteControl(configuration: configuration)
        control.accessibilityIdentifier = "capture-paste"
        control.accessibilityLabel = "Paste"
        // Siblings may be mounted in either order.
        DispatchQueue.main.async { [weak control] in control?.target = handle.view }
        return control
    }
    func updateUIView(_ control: UIPasteControl, context: Context) { control.target = handle.view }
}
