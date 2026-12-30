import AppKit
import ApplicationServices
import Core

enum WinEvent {
    case appeared   // a window we just found that was already there
    case created    // a window that opened while we were watching
    case gone, moved, resized, minimized, unminimized, focused, titled
}

// keeps a live list of every manageable window through AX observers
final class Tracker {
    private(set) var wins: [WinID: Win] = [:]
    private var observers: [pid_t: AXObserver] = [:]
    private var appEls: [pid_t: AXUIElement] = [:]
    var onEvent: ((WinEvent, Win) -> Void)?
    var onDestroyed: (() -> Void)?   // something closed that we couldn't match to a window

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            // apps aren't ready for AX the moment they launch; one look at +0.5 s
            // misses slow starters, and nothing would ask again until a window
            // happened to be noticed on screen
            for delay in [0.5, 2.0, 5.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, observers[app.processIdentifier] == nil else { return }
                    watch(app, fresh: true)
                }
            }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if app.processIdentifier > 0 { unwatch(app.processIdentifier); return }
            // an app macOS lost the pid of (see Apps): stop watching whichever process is gone
            for pid in Array(appEls.keys) where kill(pid, 0) != 0 && errno == ESRCH { unwatch(pid) }
        }
        for app in NSWorkspace.shared.runningApplications { watch(app) }
        live = true
    }

    private var live = false   // past the first look at every app

    // fresh: the app just launched, so its windows are new ones. false when it didn't answer.
    @discardableResult
    func watch(_ app: NSRunningApplication, fresh: Bool = false) -> Bool {
        guard app.activationPolicy == .regular, app.processIdentifier > 0 else { return false }
        return watch(pid: app.processIdentifier, fresh: fresh)
    }

    // by the pid the window list gives, which is right even when macOS lost the app's (see Apps)
    @discardableResult
    func watch(pid: pid_t, fresh: Bool = false) -> Bool {
        guard pid > 0, pid != getpid(), observers[pid] == nil else { return false }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 1)
        var obs: AXObserver?
        guard AXObserverCreate(pid, axCallback, &obs) == .success, let obs else { return false }
        let me = Unmanaged.passUnretained(self).toOpaque()
        // window-level "destroyed" never arrives on macOS 27, the app-level one does
        for n in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXUIElementDestroyedNotification] {
            AXObserverAddNotification(obs, el, n as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
        appEls[pid] = el
        return scan(pid, fresh: fresh)
    }

    func unwatch(_ pid: pid_t) {
        if let obs = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        appEls[pid] = nil
        for w in wins.values where w.pid == pid {
            wins[w.id] = nil
            onEvent?(.gone, w)
        }
    }

    // pick up windows we haven't seen (also used after a Space switch). false when the app
    // didn't answer in time (busy, or not answering accessibility at all)
    @discardableResult
    func scan(_ pid: pid_t, fresh: Bool = false) -> Bool {
        guard let el = appEls[pid] else { return false }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &v) == .success else { return false }
        for w in (v as? [AXUIElement]) ?? [] { add(w, pid: pid, created: fresh) }
        return true
    }

    func rescan() {
        for pid in appEls.keys { scan(pid) }
    }

    // a window on screen we don't know about: ask its app again. an app that was busy
    // when we first looked can come back with no windows, and nothing tells us later.
    // an app that doesn't answer (wechat often doesn't) held the main thread for the whole
    // timeout on every ask, every 3 s, so it's asked less and less often, up to every 10 minutes
    private var rejected: Set<WinID> = []   // windows add() turned away, logged once each
    private var lastLook: [pid_t: Date] = [:]
    private var lookWait: [pid_t: TimeInterval] = [:]
    func look(_ pid: pid_t) {
        let wait = lookWait[pid] ?? 3
        guard pid != getpid(), Date().timeIntervalSince(lastLook[pid] ?? .distantPast) > wait else { return }
        lastLook[pid] = Date()
        // a window we only notice now is one that just showed up, so it floats like any new window
        let answered: Bool
        if observers[pid] == nil, let app = Apps.app(pid) {
            // macOS's copy of an app it lost the pid of has none to watch: the window list's pid is the real one
            answered = app.processIdentifier > 0 ? watch(app, fresh: true) : app.activationPolicy == .regular && watch(pid: pid, fresh: true)
        } else {
            answered = scan(pid, fresh: true)
        }
        lookWait[pid] = answered ? 3 : min(wait * 4, 120)
    }

    @discardableResult
    func add(_ el: AXUIElement, pid: pid_t, created: Bool = false) -> Win? {
        guard let id = el.winID else { return nil }
        if let w = wins[id] { return w }
        let bundle = Apps.app(pid)?.bundleIdentifier ?? ""
        let w = Win(id: id, el: el, pid: pid, bundle: bundle)
        guard w.manageable else {
            // say why once: a silently rejected window looks exactly like one
            // reawm never saw, which made this undebuggable from the log
            if rejected.insert(id).inserted {
                let role: String? = el.get(kAXRoleAttribute)
                let sub: String? = el.get(kAXSubroleAttribute)
                note("window \(id) (\(Apps.app(pid)?.localizedName ?? "?")) not manageable yet: role \(role ?? "none") subrole \(sub ?? "none")")
            }
            return nil
        }
        rejected.remove(id)
        w.resizable = w.sizeSettable
        wins[id] = w
        if let obs = observers[pid] {
            let me = Unmanaged.passUnretained(self).toOpaque()
            for n in [kAXUIElementDestroyedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
                      kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification, kAXTitleChangedNotification] {
                AXObserverAddNotification(obs, el, n as CFString, me)
            }
        }
        onEvent?(created ? .created : .appeared, w)
        return w
    }

    func win(for el: AXUIElement, pid: pid_t) -> Win? {
        if let id = el.winID, let w = wins[id] { return w }
        // destroyed elements can't report their id (or pid) any more
        return wins.values.first { CFEqual($0.el, el) }
    }

    // a window that's gone without telling us
    func forget(_ id: WinID) {
        wins[id] = nil
    }

    func handle(_ el: AXUIElement, _ name: String) {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        switch name {
        case kAXWindowCreatedNotification:
            // give the window a moment to settle its role and size; a slow app
            // (Electron) may not be manageable at the first look, so ask again
            for delay in [0.15, 0.6, 1.5, 4.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, let id = el.winID, wins[id] == nil else { return }
                    add(el, pid: pid, created: true)
                }
            }
        case kAXFocusedWindowChangedNotification:
            // the element here is the newly focused window
            // a window we've never seen getting focus is almost always one that just opened
            if let w = win(for: el, pid: pid) ?? add(el, pid: pid, created: live) {
                onEvent?(.focused, w)
            } else {
                scan(pid, fresh: live)   // focused but not manageable yet: ask the app for all its windows
            }
        case kAXUIElementDestroyedNotification:
            if let w = win(for: el, pid: pid) {
                wins[w.id] = nil
                onEvent?(.gone, w)
            } else {
                onDestroyed?()
            }
        case kAXWindowMovedNotification:
            if let w = win(for: el, pid: pid) { onEvent?(.moved, w) }
        case kAXWindowResizedNotification:
            if let w = win(for: el, pid: pid) { onEvent?(.resized, w) }
        case kAXWindowMiniaturizedNotification:
            if let w = win(for: el, pid: pid) { onEvent?(.minimized, w) }
        case kAXWindowDeminiaturizedNotification:
            if let w = win(for: el, pid: pid) { onEvent?(.unminimized, w) }
        case kAXTitleChangedNotification:
            if let w = win(for: el, pid: pid) { onEvent?(.titled, w) }
        default: break
        }
    }

    // the window under a screen point (top-left coords), using the window server's z order.
    // called on the mouse tap's thread
    static func hit(_ pt: CGPoint, front: pid_t) -> MouseRoute.Hit? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let list: [MouseRoute.Listed] = info.compactMap { d in
            guard let id = d[kCGWindowNumber as String] as? WinID, let layer = d[kCGWindowLayer as String] as? Int,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, let r = rect(d) else { return nil }
            return .init(id: id, frame: r, layer: layer, pid: pid)
        }
        return MouseRoute.under(pt, in: list, front: front, me: getpid())
    }

    static func bounds(_ id: WinID) -> CGRect? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first.flatMap(rect)
    }

    static func rect(_ d: [String: Any]) -> CGRect? {
        guard let b = d[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
    }
}

private func axCallback(_ obs: AXObserver, _ el: AXUIElement, _ name: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let t = Unmanaged<Tracker>.fromOpaque(refcon).takeUnretainedValue()
    t.handle(el, name as String)
}
