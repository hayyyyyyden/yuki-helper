import AppKit
import HelperKit

/// v0 renderer: one SF Symbol template image in the menu bar per agent state.
///
/// This is the simple end of the `StatusItemRenderer` seam. The future running
/// character is a drop-in sibling — a `SpriteStatusRenderer` that animates frames
/// on `item.button` (timer-driven) off the SAME `HelperStatus`; nothing else in
/// the app changes.
@MainActor
final class SymbolStatusRenderer: StatusItemRenderer {
    private let item: NSStatusItem

    init(_ item: NSStatusItem) { self.item = item }

    func render(_ status: HelperStatus) {
        guard let button = item.button else { return }
        let name = HelperIcon.symbolName(for: status)
        let tip = HelperIcon.tooltip(for: status)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: tip)
            ?? NSImage(systemSymbolName: "questionmark", accessibilityDescription: tip)
        image?.isTemplate = true
        button.image = image
        button.toolTip = tip
        button.appearsDisabled = !status.connected   // dim when the engine is offline
    }
}
