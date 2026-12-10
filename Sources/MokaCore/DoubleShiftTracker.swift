import AppKit

/// Detects a quick double tap of Shift (Search Everywhere).
public struct DoubleShiftTracker {
    private var lastShiftUp: TimeInterval = 0
    private var shiftDown = false
    private var dirty = false

    public init() {}

    public mutating func handle(_ event: NSEvent) -> Bool {
        if event.type == .keyDown { dirty = true; lastShiftUp = 0; return false }
        let shift = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .shift
        let none = event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
        if shift && !shiftDown { shiftDown = true; dirty = false; return false }
        if none && shiftDown {
            shiftDown = false
            if dirty { lastShiftUp = 0; return false }
            let now = event.timestamp
            if lastShiftUp > 0 && now - lastShiftUp < 0.4 { lastShiftUp = 0; return true }
            lastShiftUp = now
            return false
        }
        if !shift && !none { dirty = true; shiftDown = false }
        return false
    }
}
