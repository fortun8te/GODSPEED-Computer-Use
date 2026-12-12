import AppKit
@testable import OpenComputerUseKit

extension NSWindow {
    /// Exercise the real WindowServer without placing fixtures over anyone's work.
    /// Keep a window number even on systems that remove zero-alpha windows from the stack.
    @MainActor func orderCursorFixtureInBackground() {
        ignoresMouseEvents = true
        animationBehavior = .none
        hasShadow = false
        if OverlayTestVisibility.hidden { alphaValue = 0.001 }
        orderBack(nil)
    }
}
