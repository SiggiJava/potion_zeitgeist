import AppKit

/// The app's only window. It shows what the app is doing while it starts,
/// stops, backs up or restores, and errors and results with buttons. It is
/// never modal, so the app keeps reacting (to Quit, for example).
@MainActor
final class StatusWindow: NSObject {
    struct Button {
        let title: String
        let action: @MainActor () -> Void
    }

    private static let width: CGFloat = 480
    private static let iconSize: CGFloat = 56
    private static let inset: CGFloat = 20
    private static let textWidth = width - 2 * inset - iconSize - 16

    private let window: NSWindow
    private var actions: [@MainActor () -> Void] = []
    private var placed = false
    private var snapshots = 0

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: StatusWindow.width, height: 120),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: true)
        window.title = "Potion Zeitgeist"
        window.isReleasedWhenClosed = false
        super.init()
    }

    var isVisible: Bool { window.isVisible }

    /// A spinning wheel and what the app is doing.
    func showProgress(_ text: String) {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.startAnimation(nil)
        let row = NSStackView(views: [spinner, label(text, bold: false)])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        present([row], buttons: [], beside: .centerY)
    }

    /// A title, a text, details (log lines, selectable) and buttons; the
    /// first button is the default one (Return) and stands on the right.
    func showMessage(_ title: String, _ text: String = "", details: String = "", buttons: [Button]) {
        var body: [NSView] = [label(title, bold: true)]
        if !text.isEmpty {
            body.append(label(text, bold: false))
        }
        if !details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body.append(detailsView(details))
        }
        present(body, buttons: buttons)
    }

    func show() {
        guard window.contentView != nil else { return }
        if !placed {
            window.center()
            placed = true
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func close() {
        window.orderOut(nil)
    }

    @objc private func pressed(_ sender: NSButton) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag]()
    }

    /// `beside` places the text next to the icon: at its top (messages) or
    /// at its middle (one line of progress).
    private func present(_ body: [NSView], buttons: [Button], beside: NSLayoutConstraint.Attribute = .top) {
        actions = buttons.map { $0.action }

        let text = NSStackView(views: body)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 8

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: StatusWindow.iconSize),
            icon.heightAnchor.constraint(equalToConstant: StatusWindow.iconSize),
        ])

        let top = NSStackView(views: [icon, text])
        top.orientation = .horizontal
        top.alignment = beside
        top.spacing = 16

        var rows: [NSView] = [top]
        if !buttons.isEmpty {
            // A spacer pushes the buttons to the right edge.
            let spacer = NSView()
            spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            var views: [NSView] = [spacer]
            for (index, button) in buttons.enumerated().reversed() {
                let control = NSButton(title: button.title, target: self, action: #selector(pressed(_:)))
                control.tag = index
                control.bezelStyle = .push
                if index == 0 {
                    control.keyEquivalent = "\r"
                }
                views.append(control)
            }
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.spacing = 8
            rows.append(row)
        }

        let content = NSStackView(views: rows)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 18
        content.edgeInsets = NSEdgeInsets(
            top: StatusWindow.inset, left: StatusWindow.inset, bottom: StatusWindow.inset, right: StatusWindow.inset)
        content.translatesAutoresizingMaskIntoConstraints = false
        for row in rows {
            row.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -2 * StatusWindow.inset).isActive = true
        }

        let container = NSView()
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(equalToConstant: StatusWindow.width),
        ])
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        window.setContentSize(container.fittingSize)
        show()
        saveSnapshot()
    }

    private func label(_ text: String, bold: Bool) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = bold ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 12)
        field.preferredMaxLayoutWidth = StatusWindow.textWidth
        field.isSelectable = true
        return field
    }

    /// Log lines in a small scrolling box, selectable for copying. The box
    /// is as high as its text (a path, for example), at most 130 points.
    private func detailsView(_ details: String) -> NSView {
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        // The text's height at the box's width, less its border and the
        // text view's padding.
        let needed = (details as NSString).boundingRect(
            with: NSSize(width: StatusWindow.textWidth - 16, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]).height
        let height = min(130, max(24, ceil(needed) + 10))

        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        scroll.hasHorizontalScroller = false
        if let textView = scroll.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.font = font
            textView.string = details
            textView.scrollToEndOfDocument(nil)
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: StatusWindow.textWidth),
            scroll.heightAnchor.constraint(equalToConstant: height),
        ])
        return scroll
    }

    /// In the tests in CI (PZ_SELFTEST_SNAPSHOTS=<folder>): a picture of the
    /// window's content, drawn by the app itself.
    private func saveSnapshot() {
        guard let folder = SelfTest.snapshotFolder, let view = window.contentView,
              let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: image)
        snapshots += 1
        let file = URL(fileURLWithPath: folder).appendingPathComponent(String(format: "window-%02d.png", snapshots))
        try? image.representation(using: .png, properties: [:])?.write(to: file)
    }
}
