import AppKit
import SwiftUI
import CerberusModels

/// A host browser row: a folder, or a host with its system's logo (the server symbol until a connection has found it
/// out) and a small mark at the end while it has a session.
@MainActor
final class HostCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("HostCell")

    private let iconView = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private let statusView = NSImageView()
    private var row: HostBrowserRow?
    private var isWindowActive = true

    private static let leadingInset: CGFloat = 2
    private static let trailingInset: CGFloat = 6
    private static let spacing: CGFloat = 6

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        identifier = Self.identifier
        imageView = iconView
        textField = nameField

        iconView.imageScaling = .scaleProportionallyUpOrDown
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.usesSingleLineMode = true
        nameField.cell?.wraps = false
        statusView.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        statusView.setAccessibilityElement(false)
        for view in [iconView, nameField, statusView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        let bounds = bounds
        let x = Self.leadingInset
        // The icon follows the row height, so it scales with the system's sidebar icon size.
        let side = min(max(bounds.height - 6, 12), 18)
        iconView.frame = NSRect(x: x, y: (bounds.height - side) / 2, width: side, height: side)
        var trailing = bounds.maxX - Self.trailingInset
        if !statusView.isHidden {
            let size = statusView.intrinsicContentSize
            statusView.frame = NSRect(
                x: trailing - size.width, y: (bounds.height - size.height) / 2, width: size.width, height: size.height
            )
            trailing = statusView.frame.minX - Self.spacing
        }
        let nameX = iconView.frame.maxX + Self.spacing
        let nameHeight = nameField.intrinsicContentSize.height
        nameField.frame = NSRect(
            x: nameX, y: (bounds.height - nameHeight) / 2, width: max(trailing - nameX, 0), height: nameHeight
        )
    }

    /// The row view sets this: `.emphasized` on the accent-coloured highlight of a key window.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func configure(_ row: HostBrowserRow, isEditing: Bool, isWindowActive: Bool) {
        self.row = row
        self.isWindowActive = isWindowActive
        if !isEditing { nameField.stringValue = row.title }
        let showsStatus = row.status.map { !$0.isIdle } ?? false
        if statusView.isHidden == showsStatus { needsLayout = true }
        statusView.isHidden = !showsStatus
        if let status = row.status, showsStatus {
            statusView.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil)
        }
        toolTip = row.tooltip
        nameField.setAccessibilityLabel(row.accessibilityLabel)
        updateIcon()
        updateColors()
    }

    private func updateIcon() {
        guard let row else { return }
        switch row.kind {
        case .folder:
            iconView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
            iconView.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        case .host:
            if let os = row.os, let logo = NSImage(named: os.iconName) {
                iconView.image = logo
                iconView.symbolConfiguration = nil
                iconView.setAccessibilityLabel(os.displayName)
            } else {
                iconView.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)
                iconView.symbolConfiguration = .init(pointSize: 12, weight: .regular)
            }
        }
    }

    /// White on the accent-coloured highlight; otherwise the folder's colour, the session's state, and text that dims
    /// with the window. Tints stay when the window is inactive; the text and neutral symbols fade.
    private func updateColors() {
        guard let row else { return }
        let onHighlight = backgroundStyle == .emphasized
        let text: NSColor = isWindowActive ? .labelColor : .labelColor.withAlphaComponent(0.42)
        let neutral: NSColor = isWindowActive ? .secondaryLabelColor : .labelColor.withAlphaComponent(0.3)
        if !nameField.isEditable { nameField.textColor = onHighlight ? .alternateSelectedControlTextColor : text }
        switch row.kind {
        case .folder:
            iconView.contentTintColor = onHighlight
                ? .alternateSelectedControlTextColor
                : row.color.map { NSColor($0.color) } ?? .controlAccentColor
        case .host:
            let status = row.status
            iconView.contentTintColor = onHighlight
                ? .alternateSelectedControlTextColor
                : (status?.tintsServerIcon == true ? status?.color : neutral)
            statusView.contentTintColor = onHighlight ? .alternateSelectedControlTextColor : status?.color
        }
    }

    func beginEditing(name: String) {
        nameField.setAccessibilityIdentifier("sidebar-rename")
        nameField.isEditable = true
        nameField.isSelectable = true
        nameField.isBezeled = false
        nameField.drawsBackground = true
        nameField.backgroundColor = .textBackgroundColor
        nameField.textColor = .labelColor
        nameField.lineBreakMode = .byClipping
        nameField.cell?.isScrollable = true
        nameField.stringValue = name
    }

    func endEditing() {
        nameField.setAccessibilityIdentifier(nil)
        nameField.isEditable = false
        nameField.isSelectable = false
        nameField.drawsBackground = false
        nameField.cell?.isScrollable = false
        nameField.lineBreakMode = .byTruncatingMiddle
        updateColors()
    }
}
