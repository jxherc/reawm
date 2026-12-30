import AppKit
import ApplicationServices
import Core

// private but used by every mac window manager: AX element -> CGWindowID
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ el: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

extension AXUIElement {
    func get<T>(_ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, attr as CFString, &v) == .success else { return nil }
        return v as? T
    }

    func set(_ attr: String, _ v: CFTypeRef) {
        AXUIElementSetAttributeValue(self, attr as CFString, v)
    }

    var point: CGPoint? {
        guard let v: AXValue = get(kAXPositionAttribute) else { return nil }
        var p = CGPoint.zero
        AXValueGetValue(v, .cgPoint, &p)
        return p
    }

    var size: CGSize? {
        guard let v: AXValue = get(kAXSizeAttribute) else { return nil }
        var s = CGSize.zero
        AXValueGetValue(v, .cgSize, &s)
        return s
    }

    var winID: WinID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(self, &id) == .success, id != 0 else { return nil }
        return id
    }
}

// macOS can list a running app without its process id: Discord relaunches itself after an
// update outside the normal launch path, and its NSRunningApplication then has pid -1, so
// looking it up by pid finds nothing. the window list's owner pid is right, so go by that.
enum Apps {
    static func app(_ pid: pid_t) -> NSRunningApplication? {
        if let a = NSRunningApplication(processIdentifier: pid) { return a }
        guard let path = exe(pid) else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.processIdentifier <= 0 && $0.executableURL?.path == path }
    }

    // the real pid of an app macOS hands us (in a notification, as the front app): the
    // process with windows that runs its executable
    static func pid(_ a: NSRunningApplication?) -> pid_t? {
        guard let a else { return nil }
        if a.processIdentifier > 0 { return a.processIdentifier }
        guard let path = a.executableURL?.path,
              let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return Set(info.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t }).first { exe($0) == path }
    }

    static func exe(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard pid > 0, proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    static var front: pid_t? { pid(NSWorkspace.shared.frontmostApplication) }
}

// one real window of another app
final class Win {
    let id: WinID
    let el: AXUIElement
    let pid: pid_t
    let bundle: String

    // last frame we set, so our own moves don't look like user drags
    var placed: CGRect?
    // fixed-size windows (WeChat, settings panes) can be moved but never tabbed
    var resizable = true

    init(id: WinID, el: AXUIElement, pid: pid_t, bundle: String) {
        self.id = id
        self.el = el
        self.pid = pid
        self.bundle = bundle
    }

    var app: NSRunningApplication? { Apps.app(pid) }
    var title: String { el.get(kAXTitleAttribute) ?? "" }
    var minimized: Bool { el.get(kAXMinimizedAttribute) ?? false }
    var fullscreen: Bool { el.get("AXFullScreen") ?? false }

    var frame: CGRect? {
        guard let p = el.point, let s = el.size else { return nil }
        return CGRect(origin: p, size: s)
    }

    // native AppKit apps (Safari, Finder) animate AX position/size sets when
    // AXEnhancedUserInterface is on: the window visibly slides/shrinks to its
    // parked corner and springs back on tab switch instead of jumping.
    // window managers turn it off for the move and restore it after.
    private func withoutAnimation(_ body: () -> Void) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let enhanced: Bool = app.get("AXEnhancedUserInterface") ?? false
        if enhanced { app.set("AXEnhancedUserInterface", kCFBooleanFalse) }
        body()
        if enhanced { app.set("AXEnhancedUserInterface", kCFBooleanTrue) }
    }

    func setFrame(_ r: CGRect) {
        // round, don't use .integral: that grows the size when the origin is fractional
        let r = CGRect(x: r.minX.rounded(), y: r.minY.rounded(), width: r.width.rounded(), height: r.height.rounded())
        placed = r
        var p = r.origin, s = r.size
        // size, move, size again: apps clamp size to the screen they're on, so the
        // first size can be wrong when crossing displays
        withoutAnimation {
            if let sv = AXValueCreate(.cgSize, &s) { el.set(kAXSizeAttribute, sv) }
            if let pv = AXValueCreate(.cgPoint, &p) { el.set(kAXPositionAttribute, pv) }
            if let sv = AXValueCreate(.cgSize, &s) { el.set(kAXSizeAttribute, sv) }
        }
    }

    func move(to p: CGPoint) {
        var p = p
        withoutAnimation {
            if let pv = AXValueCreate(.cgPoint, &p) { el.set(kAXPositionAttribute, pv) }
        }
        placed = frame
    }

    func raise() {
        AXUIElementPerformAction(el, kAXRaiseAction as CFString)
    }

    func focus() {
        raise()
        // an app macOS lost the pid of can't be activated through its NSRunningApplication
        if NSRunningApplication(processIdentifier: pid) != nil {
            app?.activate()
        } else {
            AXUIElementCreateApplication(pid).set(kAXFrontmostAttribute, kCFBooleanTrue)
        }
    }

    func close() {
        guard let b: AXUIElement = el.get(kAXCloseButtonAttribute) else { return }
        AXUIElementPerformAction(b, kAXPressAction as CFString)
    }

    func minimize() { el.set(kAXMinimizedAttribute, kCFBooleanTrue) }

    // standard, user-facing windows we can at least move
    var manageable: Bool {
        let role: String? = el.get(kAXRoleAttribute)
        let sub: String? = el.get(kAXSubroleAttribute)
        guard role == kAXWindowRole, sub == kAXStandardWindowSubrole else { return false }
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(el, kAXPositionAttribute as CFString, &settable)
        return settable.boolValue
    }

    // a window that can go full screen takes any size. settings panes and fixed tool
    // windows have no (or a disabled) full screen button, so they stay out of bars.
    var dynamic: Bool {
        guard resizable, let b: AXUIElement = el.get(kAXFullScreenButtonAttribute) else { return false }
        let on: Bool? = b.get(kAXEnabledAttribute)
        return on ?? false
    }

    var sizeSettable: Bool {
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(el, kAXSizeAttribute as CFString, &settable)
        return settable.boolValue
    }
}

enum Access {
    static var trusted: Bool { AXIsProcessTrusted() }

    // a fresh macOS 27.2 showed neither the prompt nor reawm in the list, so open the
    // list too: reawm gets added there with +
    static func ask() {
        let k = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([k: true] as CFDictionary)
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(u)
        }
    }
}
