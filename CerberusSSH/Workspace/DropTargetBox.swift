import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// A sidebar row being dragged (Custom Order; see ``HostBrowserController``). Declared in Info.plist.
    nonisolated static let sidebarNode = UTType(exportedAs: "com.mythicalsoft.CerberusSSH.sidebar-node", conformingTo: .data)
}

/// The box round a row that a drop would go into: a folder in a file pane.
struct DropTargetBox: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 5)
            .stroke(Color.accentColor, lineWidth: 2)
            .background(Color.accentColor.opacity(0.12).clipShape(RoundedRectangle(cornerRadius: 5)))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .allowsHitTesting(false)
    }
}
