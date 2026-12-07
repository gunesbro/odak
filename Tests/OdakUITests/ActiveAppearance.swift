import AppKit
import ObjectiveC

/// Test-only: makes snapshot windows draw with the active appearance on CI, where the test runner is never the
/// active app (standard controls draw the accent colour, coloured traffic lights and an emphasized list selection
/// only in the key window of the active app). While `isForced`, `-[NSApplication isActive]` answers YES, and
/// `-[NSWindow isKeyWindow]` / `isMainWindow` answer YES for windows tagged with `tag(_:)`. Installed once
/// (runtime swizzle of those three methods); every other window and every other test sees AppKit's own answers.
enum ActiveAppearance {
    /// Set by the snapshot test classes in setUp, cleared in tearDown.
    nonisolated(unsafe) static var isForced = false
    /// The tagged windows (main thread only).
    nonisolated(unsafe) private static var tagged = Set<ObjectIdentifier>()

    private typealias BoolGetter = @convention(c) (AnyObject, Selector) -> Bool

    /// Installs the swizzles (once) and turns them on.
    static func begin() {
        _ = installed
        isForced = true
    }

    static func end() {
        isForced = false
        tagged.removeAll()
    }

    /// Tags `window` so it reports itself key and main while forced.
    @MainActor
    static func tag(_ window: NSWindow) {
        tagged.insert(ObjectIdentifier(window))
    }

    private static let installed: Bool = {
        override(NSApplication.self, #selector(getter: NSApplication.isActive)) { _ in true }
        override(NSWindow.self, #selector(getter: NSWindow.isKeyWindow)) { object in
            tagged.contains(ObjectIdentifier(object))
        }
        override(NSWindow.self, #selector(getter: NSWindow.isMainWindow)) { object in
            tagged.contains(ObjectIdentifier(object))
        }
        return true
    }()

    /// Replaces `selector` of `cls` with one that answers YES while forced and `applies(self)`, else the original.
    private static func override(_ cls: AnyClass, _ selector: Selector, applies: @escaping (AnyObject) -> Bool) {
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: BoolGetter.self)
        let block: @convention(block) (AnyObject) -> Bool = { object in
            if isForced, applies(object) { return true }
            return original(object, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}

/// A snapshot window: never moved or shrunk to fit the (possibly small) screen of a CI runner, able to become
/// key and main, and answering AppKit's (private) active-appearance queries with YES, which the title bar and
/// controls draw from. Test-only; the app never does this.
final class SnapshotWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
    @objc func _hasMainAppearance() -> Bool { true }
}

extension NSView {
    /// The first view of `type` in this view's subtree (depth first), including the view itself.
    @MainActor
    func firstSubview<T: NSView>(of type: T.Type) -> T? {
        if let match = self as? T { return match }
        for sub in subviews {
            if let match = sub.firstSubview(of: type) { return match }
        }
        return nil
    }

    /// Every view of `type` in this view's subtree.
    @MainActor
    func allSubviews<T: NSView>(of type: T.Type) -> [T] {
        var out: [T] = []
        if let match = self as? T { out.append(match) }
        for sub in subviews { out += sub.allSubviews(of: type) }
        return out
    }
}

/// Gives the first list (sidebar outline / table) in `window` keyboard focus, so its selection is drawn
/// emphasized (accent background) as when the person works in the list. A text field being edited keeps focus.
@MainActor
func focusFirstList(in window: NSWindow) {
    if window.firstResponder is NSText || window.firstResponder is NSTextField { return }
    if let table = window.contentView?.firstSubview(of: NSTableView.self) {
        window.makeFirstResponder(table)
    }
}
