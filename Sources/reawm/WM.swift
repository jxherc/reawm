import AppKit
import Core
import os

// tab groups for any windows: drop a window on another one's title bar and they
// become tabs in one frame, with a browser-style strip on top
@MainActor
final class WM {
    let tracker = Tracker()
    let tap = Tap()
    let keys = Hotkeys()
    let keyTap = KeyTap()
    var groups = Groups()
    var onChange: (() -> Void)?
    var menuBarLook: () -> NSAppearance? = { nil }   // what macOS draws the menu bar's text with

    private var strips: [UUID: Strip] = [:]
    private var frames: [UUID: CGRect] = [:]   // each group's frame, for when its shown window is gone
    private var parked: Set<WinID> = []
    private var parkedAt: [WinID: Date] = [:]
    private var icons: [pid_t: NSImage] = [:]
    private let hint = Hint()
    private var grab: Grab?
    private var tear: Tear?
    private var timer: Timer?
    private var saveSoon: DispatchWorkItem?
    private var started = false
    private var quietUntil = Date.distantPast   // focus reports right after our own switch are stale
    private var homes: [String: UUID] = [:]      // display + Space -> the bar every window there joins
    private var orig: [WinID: CGRect] = [:]      // where a window was before it became a tab
    private var loose: Set<WinID> = []           // pulled out by hand, so auto tabbing leaves it alone
    private var late: [WinID: (at: Date, wait: TimeInterval)] = [:]   // couldn't join when they opened, looked at again
    private var ready = false
    private var cameFrom: [UUID: WinID] = [:]   // the tab shown before the current one, per group
    private var lastShown: [WinID: Date] = [:]
    private var unfit: Set<WinID> = []            // can't be resized freely; tried again after a restart
    private var own: [WinID: CGRect] = [:]        // put into a bar by hand but can't take its size: where it shows instead
    private var accepted: [UUID: CGRect] = [:]    // what the shown window made of the group frame
    private var returnTo: [WinID: WinID] = [:]    // a vanished tab -> a window of the bar it left
    private var seen: [UUID: (f: CGRect, since: Date)] = [:]   // shown window's frame and how long it's held
    private var mcOpen = false
    private var asleep = false
    private var holdUntil = Date.distantPast
    private var resumeWork: DispatchWorkItem?
    private let barsUp = OSAllocatedUnfairLock(initialState: false)   // for the key tap's thread

    private var cand: (t: Target, at: CGPoint)?
    private var armed: Target?
    private var armSoon: DispatchWorkItem?

    // a press on a window that may turn into a title-bar drag
    struct Grab {
        var win: Win
        var start: CGRect
        var at: CGPoint   // pointer at the press
        var moving = false
        var resizing = false
        var edges: Set<Settings.Side> = []   // which edges a resize is dragging
        var edgesKnown = false
        var pulling = false   // pressed on its title bar with ⌥⌘ held: a drag takes it out of its bar
    }

    // a window being moved or resized by hand. a press that drags content out of a
    // window (a file, some text) isn't one, and switching tabs mid-drag must still work.
    var windowDrag: Bool { grab.map { $0.moving || $0.resizing } ?? false }

    // a tab pulled off its strip, following the mouse
    struct Tear {
        var win: Win
        var grip: CGPoint
    }

    // where a dragged window would become a tab
    struct Target {
        var win: WinID
        var index: Int?
        var rect: CGRect
    }

    // MARK: start

    func start() {
        guard !started else { return }
        started = true
        note("reawm \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev") started, pid \(getpid())")
        load()
        tracker.onEvent = { [weak self] e, w in self?.event(e, w) }
        tracker.onDestroyed = { [weak self] in self?.reapSoon() }
        tracker.start()
        // AX only lists windows on the current Space, so ask the window server what still exists
        groups.prune(keeping: existing())

        let route = MouseRoute(on: .main, pullKeys: Self.pullKeys, hit: Tracker.hit, frame: Tracker.bounds) { [weak self] t, p, k, h, now in
            MainActor.assumeIsolated { self?.mouse(t, p, k, h, now) ?? (nil, []) }
        }
        tap.onMouse = { t, p, k, front in
            switch t {
            case .leftMouseDown: route.send(.down, p, k, front: front)
            case .leftMouseDragged: route.send(.drag, p, k)
            default: route.send(.up, p, k)
            }
        }
        tap.onLost = { route.lost() }
        if !tap.start() { NSLog("reawm: event tap failed, dragging windows into tabs is off") }
        keyTap.onKey = { [weak self] k, f, rep in self?.shortcut(k, f, rep) ?? false }
        if !keyTap.start() {
            NSLog("reawm: key tap failed, falling back to Carbon hotkeys")
            bindKeys()
        }

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }
        nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { if let pid = Apps.pid(app) { self?.hidden(pid) } }
        }
        nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { if let pid = Apps.pid(app) { self?.unhidden(pid) } }
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { if let pid = Apps.pid(app) { self?.activated(pid) } }
        }
        // displays plugged in or out, or waking: give macOS a moment to move windows first
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hold(1) }
        }
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                note("displays asleep")
                self?.asleep = true
            }
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                note("displays awake")
                self?.asleep = false
                self?.hold(2)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if !Settings.paused { groups.all.forEach { show($0, at: frames[$0.id]) } }
        displaysChanged()   // the displays may not be the ones the bars were saved on
        ready = true
        adoptAll()
        changed()
    }

    // MARK: events from windows

    func event(_ e: WinEvent, _ w: Win) {
        guard !Settings.paused else { return }
        if held && (e == .focused || e == .moved || e == .resized) { return }
        switch e {
        case .gone:
            parked.remove(w.id)
            guard let g = groups.group(of: w.id) else { return }
            let shown = g.active == w.id
            groups.remove(w.id)
            settle(g, shownLeft: shown)
            // apps that only hide a window on close make it look destroyed, but it still
            // exists: if it shows up again it rejoins this bar
            if exists(w.id), let partner = g.wins.first { returnTo[w.id] = partner }
        case .focused:
            late[w.id]?.at = .distantPast   // you're reaching for it: look at the next tick
            // a hidden tab you reach some other way (⌘`, the Dock, Window menu) comes to the front
            guard tear == nil, let g = groups.group(of: w.id), w.frame != nil, Spaces.showing(w.id), !w.fullscreen else { return }
            if g.active == w.id { glue(g); return }
            // only the app in front can pull its window forward: apps in the back re-report
            // focus when we move their windows, and following that flips tabs back and forth.
            // the focus report can beat the activation, so look again a moment later.
            guard Date() >= quietUntil else { return }
            if Apps.front == w.pid {
                switchTo(w.id, in: g, focus: false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.follow(app: w.pid) }
            }
        case .moved, .resized:
            guard let g = groups.group(of: w.id) else { return }
            if g.active == w.id { follow(g) } else { summoned(w.id, in: g, at: w.frame) }
        case .titled:
            if let g = groups.group(of: w.id) { glue(g) }
        case .minimized:
            // minimizing the shown tab minimizes the whole bar: the other tabs are tucked
            // away already, so the bar just hides and comes back with that window
            guard let g = groups.group(of: w.id), g.active == w.id else { return }
            note("bar minimized with \(w.id)")
            glue(g)
        case .unminimized:
            if let g = groups.group(of: w.id) {
                if g.active == w.id { glue(g) } else { switchTo(w.id, in: g, focus: false) }
            } else {
                adoptSoon(w)
            }
        case .appeared:
            adoptSoon(w)
        case .created:
            // a window that just opened joins its display's bar as the shown tab if it can
            // take any size. settings panes and fixed-size windows float on top instead.
            if ready, let partner = returnTo.removeValue(forKey: w.id) { rejoin(w, partner); return }
            adoptSoon(w)
        }
    }

    // displays came or went and macOS moved windows onto what's left. bars that end up
    // on the same display and Space fold into one (the one in front keeps its shown tab),
    // and a bar that no longer fits its screen takes the screen's size.
    func displaysChanged() {
        guard !Settings.paused else { return }
        let live = onScreen()
        var z: [WinID: Int] = [:]
        if let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for (i, d) in info.enumerated() { if let id = d[kCGWindowNumber as String] as? WinID { z[id] = i } }
        }
        var kept: [String: Group] = [:]
        for g in groups.all.sorted(by: { (z[$0.active] ?? .max) < (z[$1.active] ?? .max) }) {
            guard groups.all.contains(where: { $0 === g }), let f0 = live[g.active] ?? frames[g.id],
                  let d = Display.at(CGPoint(x: f0.midX, y: f0.midY)) else { continue }
            var f = frames[g.id] ?? f0
            if !d.visible.insetBy(dx: -2, dy: -2).contains(f) { f = homeFrame(d) }
            let k = homeKey(d, g.active)
            if Settings.autoTab, let into = kept[k] {
                note("bar \(g.id.uuidString.prefix(4)) folds into the bar on display \(d.uuid.prefix(4))")
                for id in g.wins { groups.join(id, onto: into.active, select: false) }
                strips[g.id]?.orderOut(nil)
                strips[g.id] = nil
                frames[g.id] = nil
                show(into, at: frames[into.id])
                continue
            }
            kept[k] = g
            if Settings.autoTab {
                homes = homes.filter { $0.value != g.id }
                homes[k] = g.id
            }
            show(g, at: f)
        }
        changed()
    }

    // macOS is moving windows around by itself: Mission Control is open, the displays
    // sleep, or they're being set up again (waking, plugged in or out). none of that is
    // the user's doing, so nothing gets tucked away, followed or refitted until it's over.
    // tucking a window then only made macOS pull it back, again and again.
    var held: Bool { mcOpen || asleep || Date() < holdUntil }

    func hold(_ s: TimeInterval) {
        holdUntil = max(holdUntil, Date().addingTimeInterval(s))
        resumeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            // still held: whatever ends it (Mission Control closing, the displays waking) holds again
            guard let self, !held else { return }
            resume()
        }
        resumeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + holdUntil.timeIntervalSinceNow + 0.05, execute: w)
    }

    func tick() {
        let mc = missionControl()
        if mc != mcOpen {
            mcOpen = mc
            note("mission control \(mc ? "opened" : "closed")")
            // let a window picked there land first
            if !mc { hold(0.4) }
        }
        glueAll()
    }

    // Mission Control draws every window as a thumbnail, and the window server then lists
    // each window where its thumbnail is: hidden tabs look like they're back on screen.
    // a bar is always as thick as we made it, so one listed thinner means Mission Control
    // is open. (the Dock's AXExpose notifications, which yabai listens to, never arrive
    // on macOS 27.)
    func missionControl() -> Bool {
        let live = onScreen()
        let top = Settings.side == .top
        return strips.values.contains { s in
            guard s.isVisible, let r = live[WinID(s.windowNumber)] else { return false }
            return abs(top ? r.height - s.frame.height : r.width - s.frame.width) > 2
        }
    }

    // after a hold: show what you picked meanwhile, and put every bar back the way it was
    private func resume() {
        guard !Settings.paused else { return }
        note("macOS is done moving windows, putting the bars back")
        tracker.rescan()
        if let pid = Apps.front { follow(app: pid) }
        displaysChanged()
        glueAll()
        adoptAll()
    }

    func spaceChanged() {
        guard !held else { return }
        tracker.rescan()
        // groups on the Space we just came to get their hidden tabs tucked away again
        let live = onScreen()
        for g in groups.all where live[g.active] != nil && !parked.contains(g.active) { show(g, at: frames[g.id]) }
        glueAll()
        adoptAll()
    }

    // ⌘H on the app whose window is showing: show another tab instead of an empty frame
    // some apps close their window by hiding the whole app (Discord does), the same as ⌘H.
    // either way its tabs leave the bar like closed windows: the tab you came from shows,
    // and they rejoin the same bar when the app is brought back.
    func hidden(_ pid: pid_t) {
        guard !Settings.paused else { return }
        for g in Array(groups.all) {
            let mine = g.wins.filter { tracker.wins[$0]?.pid == pid }
            guard !mine.isEmpty else { continue }
            if mine.contains(g.active) {
                let ok = { [tracker] (id: WinID) in tracker.wins[id].map { $0.pid != pid && !($0.app?.isHidden ?? true) } ?? false }
                let back = cameFrom[g.id].flatMap { g.wins.contains($0) && ok($0) ? $0 : nil }
                if let to = back ?? g.wins.first(where: ok) {
                    note("app \(pid) hidden, showing \(to)")
                    switchTo(to, in: g, focus: false)
                }
            }
            for id in mine {
                groups.remove(id)
                parked.remove(id)
                if let partner = g.wins.first { returnTo[id] = partner }
            }
            note("app \(pid) hidden, its \(mine.count) tab(s) leave the bar")
            settle(g, shownLeft: false)
        }
    }

    // the app is back: its windows rejoin the bars they left
    func unhidden(_ pid: pid_t) {
        guard !Settings.paused else { return }
        for (id, partner) in returnTo {
            guard let w = tracker.wins[id], w.pid == pid else { continue }
            returnTo[id] = nil
            rejoin(w, partner)
        }
    }

    // switching apps doesn't change the app's focused window, so no AX event: ask it.
    // switchers like AltTab activate first and raise the window a moment later, so ask twice.
    func activated(_ pid: pid_t) {
        guard !Settings.paused, !held else { return }
        follow(app: pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in self?.follow(app: pid) }
        glueAll()
    }

    // bring the front app's window into view
    func follow(app pid: pid_t) {
        guard !Settings.paused, !held, tear == nil, !windowDrag, Date() >= quietUntil,
              Apps.front == pid else { return }
        let el: AXUIElement? = AXUIElementCreateApplication(pid).get(kAXFocusedWindowAttribute)
        var w = el.flatMap { tracker.win(for: $0, pid: pid) }
        if let f = w, groups.group(of: f.id) == nil {   // it's showing a window of its own
            late[f.id]?.at = .distantPast
            return
        }
        if w == nil {
            // focus on nothing: show the app's most recent tab, unless one is already showing
            if groups.all.contains(where: { tracker.wins[$0.active]?.pid == pid }) { return }
            w = groups.all.flatMap(\.wins).compactMap { tracker.wins[$0] }.filter { $0.pid == pid }
                .max { (lastShown[$0.id] ?? .distantPast) < (lastShown[$1.id] ?? .distantPast) }
        }
        // an empty desktop makes Finder the front app: that's no reason to change a bar on another desktop
        guard let w, let g = groups.group(of: w.id), g.active != w.id, Spaces.showing(w.id), !w.fullscreen else { return }
        switchTo(w.id, in: g, focus: false)
    }

    // MARK: showing groups

    // the shown tab sits at the group's frame (or `at`), the rest are tucked away
    func show(_ g: Group, at forced: CGRect? = nil) {
        guard let a = tracker.wins[g.active] else { return }
        let live = parked.contains(a.id) ? nil : a.frame.flatMap { visible($0) ? $0 : nil }
        guard let raw = forced ?? (own[a.id] == nil ? live : nil) ?? frames[g.id] ?? a.frame else { return }
        // straight below the bar, so it doesn't need a push afterwards
        var f = roomy(raw)
        frames[g.id] = f
        if let o = own[a.id] {   // the bar's frame stays what the other tabs use
            f = movedUnderBar(visible(o) ? o : CGRect(origin: f.origin, size: o.size))
            own[a.id] = f
        }
        // back under the bar at this size, it took the size but not the move
        pushes[a.id] = Push(sizes: [f.size])
        vanishedTries[a.id] = nil
        place(a, f)
        lastShown[a.id] = Date()
        accepted[g.id] = nil
        let shownID = a.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, g.active == shownID, let r = tracker.wins[shownID]?.frame else { return }
            accepted[g.id] = r
        }
        // a slow app (WeChat) can drop the move out of the corner, and nothing else brings the
        // window back: its parked mark is already gone. early, so it isn't seen sitting there,
        // and again for apps that take longer
        for delay in [0.15, 0.45] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !Settings.paused, !held, g.active == shownID,
                      let w = tracker.wins[shownID], !w.minimized, !w.fullscreen,
                      w.frame.map({ !self.visible($0) }) ?? true else { return }
                note("shown tab \(shownID) never arrived, placing it again")
                quietUntil = Date().addingTimeInterval(0.35)
                w.setFrame(f)
                glue(g)
            }
        }
        for id in g.hidden { if let w = tracker.wins[id] { park(w, near: f) } }
        glue(g)
    }

    func switchTo(_ id: WinID, in g: Group, focus: Bool = true, at f: CGRect? = nil) {
        lastGroup = g.id
        note("show \(id) (\(tracker.wins[id]?.app?.localizedName ?? "?")) was \(g.active)\(focus ? "" : ", following focus")")
        // frames[g.id] is kept up to date elsewhere. reading the old tab's frame here
        // could catch it mid close animation.
        if g.active != id { cameFrom[g.id] = g.active }
        groups.select(id)
        quietUntil = Date().addingTimeInterval(0.35)
        show(g, at: f)
        if focus { tracker.wins[id]?.focus() }
        changed()
    }

    func pick(_ id: WinID) {
        guard let g = groups.group(of: id) else { return }
        if g.active == id { tracker.wins[id]?.focus() } else { switchTo(id, in: g) }
    }

    // a hidden tab back on screen without us (⌘` makes the app pull it in) is
    // the one you want: show it in the group's frame
    // a hidden tab on screen without us: ⌘` made the app pull it in, or it just came back
    // from full screen. if its app is in front it's the one you want, so it gets the bar's
    // spot; otherwise it's tucked away again so nothing overlaps.
    func summoned(_ id: WinID, in g: Group, at f: CGRect?) {
        // the window server lags a moment behind our own moves, so a fresh park can still look visible.
        // App Exposé lists a window where its thumbnail is: only where the app says it is counts.
        guard tear == nil, let f, visible(f), Date() >= quietUntil, let w = tracker.wins[id], !w.fullscreen,
              !parked.contains(id) || Date().timeIntervalSince(parkedAt[id] ?? .distantPast) > 2,
              w.frame.map(visible) ?? false else { return }
        if Apps.front == w.pid {
            note("hidden tab \(id) came back on screen, showing it")
            // at the bar's size: an app restores a window leaving full screen to a size of its own
            switchTo(id, in: g, focus: false, at: frames[g.id])
        } else {
            note("hidden tab \(id) came back on screen, tucking it away")
            park(w, near: frames[g.id] ?? f)
        }
    }

    // after a window left g, show whatever should show now
    private func settle(_ g: Group, shownLeft: Bool) {
        let f = frames[g.id]
        if g.wins.count < 2 {
            strips[g.id]?.orderOut(nil)
            strips[g.id] = nil
            frames[g.id] = nil
            if let last = g.wins.first, let w = tracker.wins[last] {
                if parked.contains(last), let f { place(w, own[last] ?? f) }
                // it's the only window left of that bar, so it gets the keyboard too
                if shownLeft {
                    quietUntil = Date().addingTimeInterval(0.35)
                    w.focus()
                }
            }
        } else if shownLeft {
            // like a browser closing a tab you just opened: back to where you were.
            // it gets focus too, or the app may hand focus to a hidden tab and you'd type into nothing.
            if let back = cameFrom[g.id], g.wins.contains(back) { groups.select(back) }
            show(g)
            quietUntil = Date().addingTimeInterval(0.6)
            tracker.wins[g.active]?.focus()
        } else {
            glue(g)
        }
        changed()
    }

    // MARK: the strip

    // put g's strip on top of its shown window, with fresh titles
    func glue(_ g: Group) {
        guard !Settings.paused, let a = tracker.wins[g.active], !parked.contains(a.id), !a.minimized, !a.fullscreen,
              let f = a.frame, !covers(f), isOnScreen(a.id) else {
            strips[g.id]?.orderOut(nil)
            return
        }
        let tabs = g.wins.compactMap { tracker.wins[$0] }.map { w in
            let t = w.title
            return Tab(id: w.id, title: t.isEmpty ? (w.app?.localizedName ?? "") : t, icon: icon(w.pid), active: w.id == g.active)
        }
        let s = strips[g.id] ?? makeStrip(g)
        s.show(stripRect(roomy(f)), tabs, above: a.id, look: menuBarLook())
        if roomy(f) != f { clampSoon(a) }
    }

    // the shown window moved or resized: move the strip along. the window can't
    // grow up into the bar's space (top-edge resize, zoom, macOS fill); a title-bar
    // move is fixed when it's let go instead, pushing mid-drag fights the drag.
    func follow(_ g: Group) {
        if let gr = grab, gr.moving, gr.win.id == g.active { return }   // the drag moves it, from the pointer
        guard let s = strips[g.id], let a = tracker.wins[g.active], !parked.contains(a.id), let f = a.frame else { return }
        if covers(f) || a.fullscreen {
            s.orderOut(nil)
            return
        }
        guard s.isVisible else { return }
        // the bar stays in its spot even while the window is too tall for a moment
        // (a zoom, a fill): it never follows the window up under the menu bar
        s.move(stripRect(roomy(f)))
        if roomy(f) != f { clampSoon(a) }
    }

    // once the window stops changing (a zoom animates through many frames), push it
    // back under the bar
    private var clampWork: [WinID: DispatchWorkItem] = [:]
    // the pushes since a window was shown or last stayed under the bar
    private struct Push {
        var count = 0
        var sizes: [CGSize] = []   // what the last push asked for, and what the app made of it
        var still: (f: CGRect, since: Date)?
        var late: CGRect?          // where it was before the last try
        var clear: Date?           // out of the bar's space since
    }
    private var pushes: [WinID: Push] = [:]
    func clampSoon(_ w: Win) {
        clampWork[w.id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !windowDrag, groups.group(of: w.id)?.active == w.id, !w.fullscreen, let f = w.frame, !covers(f) else { return }
            guard roomy(f) != f else { return }
            func near(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2 }
            var p = pushes[w.id] ?? Push()
            if let late = p.late {
                if near(late.size, f.size), hypot(late.minX - f.minX, late.minY - f.minY) < 2 { return }
                p = Push()   // someone put it somewhere else since
            }
            // a few tiling shortcuts in a row look the same as a window that won't stay put, so
            // after three pushes wait until it holds still, try once more, then leave it there
            if p.count == 3 {
                guard let still = p.still, still.f == f else {
                    p.still = (f, Date())
                    pushes[w.id] = p
                    return
                }
                guard Date().timeIntervalSince(still.since) > 1 else { return }
                note("\(w.id) keeps coming back at \(f), pushing it one last time")
                p.late = f
            }
            // shrinking keeps a tiled window's far edge off its neighbour. if it took the last
            // size and still came back, only move it, or it loses a bar's height every time
            let r = own[w.id] != nil || p.sizes.contains { near($0, f.size) } ? movedUnderBar(f) : roomy(f)
            note("pushed \(w.id) back under the bar from \(f) to \(r)")
            w.setFrame(r)
            p.count += 1
            p.clear = nil
            p.sizes = [r.size]
            // Terminal rounds to whole rows, a video player keeps its shape
            if let got = w.frame?.size, got != f.size { p.sizes.append(got) }
            pushes[w.id] = p
            if let g = groups.group(of: w.id) { keep(r, g); strips[g.id]?.move(stripRect(r)) }
        }
        clampWork[w.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    // the shown tab is at r from now on, and the other tabs with it unless it has a size of its own
    func keep(_ r: CGRect, _ g: Group) {
        if own[g.active] != nil { own[g.active] = r } else { frames[g.id] = r }
    }

    // clear of the bar at the size it has
    func movedUnderBar(_ f: CGRect) -> CGRect {
        guard let d = Display.at(CGPoint(x: f.midX, y: f.midY)) else { return f }
        let v = d.visible, g = Self.stripGap
        switch Settings.side {
        case .top:
            let top = v.minY + Settings.stripHeight + g
            return f.minY < top ? CGRect(x: f.minX, y: top, width: f.width, height: f.height) : f
        case .left:
            let left = v.minX + Settings.sideWidth + g
            return f.minX < left ? CGRect(x: left, y: f.minY, width: f.width, height: f.height) : f
        case .right:
            let right = v.maxX - Settings.sideWidth - g
            return f.maxX > right ? CGRect(x: right - f.width, y: f.minY, width: f.width, height: f.height) : f
        }
    }

    // cheap pass for every group: follow moves, hide strips whose window went away
    // (other Space, app hidden, minimized). titles only change through glue().
    private var lastLook: NSAppearance.Name?
    private var lastGroup: UUID?   // the bar you last switched in
    private var missingSince: [UUID: Date] = [:]   // when a bar's shown window left the screen
    private var wasLive: Set<WinID> = []   // on screen at the last tick

    func glueAll() {
        guard !Settings.paused, !held else { return }
        let look = menuBarLook()
        if let look, look.name != lastLook {
            note("menu bar text is now \(look.name.rawValue)")
            lastLook = look.name
        }
        strips.values.forEach { $0.match(look) }
        reap()
        let (live, z) = listing(unknown: { [tracker] in tracker.look($0) })
        returned(live)
        // a window we already knew that only comes on screen now gets another look: the first
        // came while it couldn't join (Discord starts hidden in its tray, and showing it again
        // sends no event), so it'd sit there unmanaged under the bar
        for id in live.keys where !wasLive.contains(id) && groups.group(of: id) == nil && !parked.contains(id) && returnTo[id] == nil {
            guard let w = tracker.wins[id] else { continue }
            if stranded(live[id]!) != nil || late[id] == nil && !loose.contains(id) { adoptSoon(w) }
            late[id]?.at = Date().addingTimeInterval(0.1)
        }
        wasLive = Set(live.keys)
        lookAtLate(live)
        for g in groups.all {
            if let t = tear, g.wins.contains(t.win.id) { continue }
            if let gr = grab, gr.moving, gr.win.id == g.active { continue }
            guard let r = live[g.active], !parked.contains(g.active) else {
                strips[g.id]?.orderOut(nil)
                // the other tabs' tucked-away slivers are still on screen, so this is the bar's
                // Space and its shown window went away. it has to stay gone for a moment: going
                // full screen also leaves this Space, before macOS marks the window full screen.
                // a sliver is mostly off screen: a tab that went full screen while tucked away
                // is listed on its own Space, and isn't one.
                // right after our own switch the shown tab may still be on its way out of
                // its parked corner, so don't start counting it as gone until then
                if Date() >= quietUntil, !parked.contains(g.active), g.hidden.contains(where: { parked.contains($0) && !(live[$0].map(visible) ?? true) }) {
                    if let since = missingSince[g.id] {
                        if Date().timeIntervalSince(since) > 0.6 {
                            missingSince[g.id] = nil
                            vanished(g)
                        }
                    } else {
                        missingSince[g.id] = Date()
                    }
                } else {
                    missingSince[g.id] = nil
                }
                continue
            }
            missingSince[g.id] = nil
            // its display is switched off for tabs (menu > Displays), or the bar was dragged onto one
            if let d = Display.at(CGPoint(x: r.midX, y: r.midY)), !d.tabbed {
                dissolve(g)
                continue
            }
            // a full screen window (a video, say) owns the whole display: no bar on it, and
            // ordering the bar above it would pull the bar into its full screen Space
            if covers(r) || spans(r) && tracker.wins[g.active]?.fullscreen == true {
                strips[g.id]?.orderOut(nil)
                if tracker.wins[g.active]?.fullscreen == true { stepAside(g) }
                continue
            }
            if let h = g.hidden.first(where: { live[$0].map(visible) ?? false }) {
                summoned(h, in: g, at: live[h])
                continue
            }
            guard let s = strips[g.id], s.isVisible else { glue(g); continue }
            // the group's frame only takes a size that held still for a second, so a
            // closing window's shrink animation never becomes the size of the next tab
            // a window that keeps its own aspect ratio isn't the user resizing the bar
            if let ac = accepted[g.id], abs(ac.width - r.width) < 2, abs(ac.height - r.height) < 2 {
                seen[g.id] = nil
            } else if let sn = seen[g.id], sn.f == r {
                // App Exposé lists the window where its thumbnail is, holding still for as
                // long as it's open: a size only counts if the app has the window at it too
                if Date().timeIntervalSince(sn.since) > 1, let a = tracker.wins[g.active]?.frame,
                   abs(a.width - r.width) < 2, abs(a.height - r.height) < 2 {
                    keep(r, g)
                    accepted[g.id] = r
                }
            } else {
                seen[g.id] = (r, Date())
            }
            if roomy(r) == r {
                vanishedTries[g.active] = nil
                if let since = pushes[g.active]?.clear {
                    if Date().timeIntervalSince(since) > 1 { pushes[g.active] = nil }
                } else {
                    pushes[g.active]?.clear = Date()
                }
            } else {
                pushes[g.active]?.clear = nil
            }
            s.move(stripRect(roomy(r)))
            // re-stacking costs WindowServer even when nothing changes (about 5 % per bar at this
            // rate, measured), so only when another window got between the bar and its window
            if z[WinID(s.windowNumber)].map({ $0 + 1 }) != z[g.active] { s.order(.above, relativeTo: Int(g.active)) }
            if roomy(r) != r, let a = tracker.wins[g.active] { clampSoon(a) }
        }
    }

    // macOS doesn't reliably tell us when a window closes, so check grouped
    // windows still exist. a window missing twice in a row is gone.
    private var missing: Set<WinID> = []
    private var reapWork: DispatchWorkItem?

    func reapSoon() {
        reapWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.reap(now: true) }
        reapWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: w)
    }

    // now: right after macOS said something closed, so one miss is enough
    func reap(now: Bool = false) {
        let ids = groups.all.flatMap(\.wins)
        guard !ids.isEmpty else { return }
        let ptrs: [UnsafeRawPointer?] = ids.map { UnsafeRawPointer(bitPattern: Int($0)) }
        guard let arr = ptrs.withUnsafeBufferPointer({ CFArrayCreate(nil, UnsafeMutablePointer(mutating: $0.baseAddress), ids.count, nil) }),
              let info = CGWindowListCreateDescriptionFromArray(arr) as? [[String: Any]] else { return }
        let alive = Set(info.compactMap { $0[kCGWindowNumber as String] as? WinID })
        let gone = Set(ids).subtracting(alive)
        for id in gone where now || missing.contains(id) {
            note("closed \(id)")
            parked.remove(id)
            guard let g = groups.group(of: id) else { continue }
            let shown = g.active == id
            tracker.forget(id)
            groups.remove(id)
            settle(g, shownLeft: shown)
        }
        missing = gone
    }

    static let stripGap: CGFloat = 4

    // closing a window in many apps (Discord, Music, chat apps) only hides it, so we
    // never hear it closed. the shown tab disappearing without a minimize or ⌘H counts
    // as closed: the tab you came from shows, and if the app brings that window back
    // it rejoins this bar.
    private var vanishedTries: [WinID: Int] = [:]
    func vanished(_ g: Group) {
        guard Date() >= quietUntil, tear == nil, !windowDrag, let a = tracker.wins[g.active],
              !a.minimized, !a.fullscreen, !(a.app?.isHidden ?? false) else { return }
        // still in its corner: the app dropped our move, it didn't close. a few more tries first
        if let f = a.frame, !visible(f), let home = frames[g.id] {
            let tries = (vanishedTries[a.id] ?? 0) + 1
            vanishedTries[a.id] = tries
            if tries <= 3 {
                note("shown tab \(a.id) is still parked, placing it again (try \(tries))")
                quietUntil = Date().addingTimeInterval(0.35)
                a.setFrame(own[a.id] ?? home)
                glue(g)
                return
            }
            note("shown tab \(a.id) never took the move after 3 tries, showing the tab before it")
            vanishedTries[a.id] = nil
        }
        note("\(a.id) (\(a.app?.localizedName ?? "?")) went away, showing the tab before it")
        groups.remove(a.id)
        settle(g, shownLeft: true)
        if let partner = g.wins.first { returnTo[a.id] = partner }
    }

    // the shown tab went full screen, onto a Space of its own. the desktop it left keeps a
    // tab showing, or it'd sit empty with no bar, and windows opened meanwhile would join
    // behind a tab you can't see. nothing gets focus: that would pull you out of full
    // screen. leaving full screen brings the window back on screen, and summoned() gives
    // it the bar's spot again.
    func stepAside(_ g: Group) {
        guard tear == nil, !windowDrag, let a = tracker.wins[g.active] else { return }
        let ok = { [tracker] (id: WinID) in id != a.id && !(tracker.wins[id]?.fullscreen ?? true) }
        guard let back = cameFrom[g.id].flatMap({ g.wins.contains($0) && ok($0) ? $0 : nil }) ?? g.wins.first(where: ok) else { return }
        note("\(a.id) (\(a.app?.localizedName ?? "?")) went full screen, the desktop shows \(back)")
        switchTo(back, in: g, focus: false)
    }

    // a vanished tab's window is back on screen: it rejoins its bar as the shown tab
    func returned(_ live: [WinID: CGRect]) {
        for (id, partner) in returnTo {
            guard let w = tracker.wins[id] else {
                if !exists(id) { returnTo[id] = nil }   // really closed after all
                continue
            }
            guard let r = live[id], visible(r), !covers(r), groups.group(of: id) == nil, !w.fullscreen else { continue }
            returnTo[id] = nil
            rejoin(w, partner)
        }
    }

    func rejoin(_ w: Win, _ partner: WinID) {
        guard tracker.wins[partner] != nil else { return }
        note("\(w.id) (\(w.app?.localizedName ?? "?")) came back, rejoins its bar")
        let t = groups.group(of: partner)?.active ?? partner
        join(w, Target(win: t, index: nil, rect: .zero), byHand: false)
    }

    // the window server still has this window, on screen or not
    func exists(_ id: WinID) -> Bool {
        let ptrs: [UnsafeRawPointer?] = [UnsafeRawPointer(bitPattern: Int(id))]
        guard let arr = ptrs.withUnsafeBufferPointer({ CFArrayCreate(nil, UnsafeMutablePointer(mutating: $0.baseAddress), 1, nil) }),
              let info = CGWindowListCreateDescriptionFromArray(arr) as? [[String: Any]] else { return false }
        return !info.isEmpty
    }

    func stripRect(_ f: CGRect) -> CGRect {
        let g = Self.stripGap, h = Settings.stripHeight, w = Settings.sideWidth
        switch Settings.side {
        case .top: return CGRect(x: f.minX, y: f.minY - g - h, width: f.width, height: h)
        case .left: return CGRect(x: f.minX - g - w, y: f.minY, width: w, height: f.height)
        case .right: return CGRect(x: f.maxX + g, y: f.minY, width: w, height: f.height)
        }
    }

    func makeStrip(_ g: Group) -> Strip {
        let s = Strip()
        s.tabs.onPick = { [weak self] id in self?.pick(id) }
        s.tabs.onClose = { [weak self] id in
            self?.tracker.wins[id]?.close()
            // still there a moment later: it's asking something ("save changes?"), so show
            // it instead of leaving the sheet on a hidden window. showing it first flashed it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, groups.group(of: id) != nil, exists(id) else { return }
                pick(id)
            }
        }
        s.tabs.onMove = { [weak self] id, i in
            guard let self else { return }
            groups.move(id, to: i)
            if let g = groups.group(of: id) { glue(g) }
            changed()
        }
        s.tabs.onTear = { [weak self] id in self?.tearOff(id) }
        strips[g.id] = s
        return s
    }

    // MARK: dragging

    static let pullKeys: CGEventFlags = [.maskAlternate, .maskCommand]

    // returns where the event should land instead, when a drag hits the bar's wall, and
    // the modifier keys macOS mustn't see on it. now is the pressed window's frame, given
    // once it isn't where it was at the press (MouseRoute decides what gets here)
    func mouse(_ t: MouseRoute.Kind, _ p: CGPoint, _ k: CGEventFlags, _ h: MouseRoute.Hit?, _ now: CGRect?) -> (CGPoint?, CGEventFlags) {
        // the release may have gone by unseen (MouseRoute.lost), so nothing is held any more.
        // the bar catches up with its window by itself: follow() and the tick
        if t == .lost {
            grab = nil
            tear = nil
            _ = endAim()
            return (nil, [])
        }
        guard !Settings.paused else { return (nil, []) }
        if tear != nil { tearMouse(t, p); return (nil, []) }
        let pullKeys = Self.pullKeys
        switch t {
        case .down:
            guard let h, let w = tracker.wins[h.id] else { grab = nil; return (nil, []) }
            let f = h.frame
            var g = Grab(win: w, start: f, at: p)
            // ⌥⌘ on the shown window's title bar pulls it out of its bar. macOS would take
            // a drag with ⌥ held for its own tiling, so it never sees those keys on this drag.
            g.pulling = k.contains(pullKeys) && groups.group(of: w.id)?.active == w.id && p.y <= f.minY + Settings.titleBand
            grab = g
            return (nil, g.pulling ? pullKeys : [])
        case .drag:
            guard var g = grab else { return (nil, []) }
            var p = p
            if !g.moving, !g.resizing, let f = now {
                if f.size != g.start.size { g.resizing = true } else if f.origin != g.start.origin { g.moving = true }
            }
            // which edges a resize drags
            if g.resizing, !g.edgesKnown, let f = now {
                g.edgesKnown = true
                if f.minY != g.start.minY { g.edges.insert(.top) }
                if f.minX != g.start.minX { g.edges.insert(.left) }
                if f.maxX != g.start.maxX { g.edges.insert(.right) }
            }
            if !g.pulling, g.moving || g.resizing, let gr = groups.group(of: g.win.id), gr.active == g.win.id {
                // the bar is a wall: the window can't be dragged into it. hold the pointer
                // there, so the window simply stops instead of snapping back later.
                let w = wall(g, p)
                if w != p {
                    p = w
                    // the event lands on the wall (see Tap), and the pointer stays there too
                    CGWarpMouseCursorPosition(p)
                    CGAssociateMouseAndMouseCursorPosition(1)   // no input pause after the warp
                }
                // the strip rides along with the pointer. waiting for macOS to report each
                // move makes it trail behind.
                if g.moving, let s = strips[gr.id], s.isVisible {
                    s.move(stripRect(g.start.offsetBy(dx: p.x - g.at.x, dy: p.y - g.at.y)))
                }
            }
            // a grouped window's title bar moves the whole group, it doesn't join anything,
            // unless ⌥⌘ is pulling it out: then it can land on another bar
            if g.moving, groups.group(of: g.win.id) == nil || g.pulling, !Settings.excluded.contains(g.win.bundle) {
                aim(p, dragging: g.win.id)
            }
            grab = g
            return (p, g.pulling ? pullKeys : [])
        case .up:
            guard let g = grab else { return (nil, []) }
            grab = nil
            let t = endAim()
            // by how far the pointer went: the window's frame can still lag behind on release
            let pulled = g.pulling && hypot(p.x - g.at.x, p.y - g.at.y) > 4
            if pulled, let gr = groups.group(of: g.win.id) { pull(g.win, from: gr) }
            if let t {
                join(g.win, t)
            } else if pulled {
                g.win.focus()
            } else if g.moving || g.resizing, let gr = groups.group(of: g.win.id), gr.active == g.win.id, let f = g.win.frame, f != g.start {
                let r = own[g.win.id] != nil ? movedUnderBar(f) : roomy(f)
                keep(r, gr)
                if r != f { show(gr, at: frames[gr.id]) } else { glue(gr) }
            }
            return (nil, g.pulling ? pullKeys : [])
        case .lost:
            return (nil, [])
        }
    }

    // the window or strip under p that a drop would join. only a window's title
    // bar counts, so ordinary moves over other windows never make tabs.
    func target(at p: CGPoint, dragging w: WinID) -> Target? {
        guard Display.at(p)?.tabbed ?? false else { return nil }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let mine = Dictionary(strips.map { (WinID($0.value.windowNumber), $0.key) }, uniquingKeysWith: { a, _ in a })
        for d in info {
            guard (d[kCGWindowLayer as String] as? Int) == 0, let id = d[kCGWindowNumber as String] as? WinID, id != w,
                  let r = bounds(d), r.contains(p) else { continue }
            if let gid = mine[id], let g = groups.all.first(where: { $0.id == gid }), let s = strips[gid] {
                let slot = s.tabs.insertion(at: NSPoint(x: p.x - r.minX, y: p.y - r.minY))
                let f = frames[g.id] ?? r
                return Target(win: g.active, index: min(slot, g.wins.count), rect: f.union(stripRect(f)))
            }
            // something else is on top here
            guard let t = tracker.wins[id], t.resizable || own[id] != nil, !parked.contains(id), !Settings.excluded.contains(t.bundle),
                  p.y <= r.minY + Settings.titleBand else { return nil }
            return Target(win: id, index: nil, rect: r.union(stripRect(r)))
        }
        return nil
    }

    // a target only counts once the pointer has rested on it a moment, so
    // dragging a window across other title bars never makes tabs by accident
    func aim(_ p: CGPoint, dragging w: WinID) {
        let t = target(at: p, dragging: w)
        if let t, let c = cand, c.t.win == t.win {
            if armed != nil {
                armed = t
                hint.show(t.rect)
                return
            }
            if hypot(p.x - c.at.x, p.y - c.at.y) < 10 { return }
        }
        armSoon?.cancel()
        armed = nil
        hint.show(nil)
        cand = t.map { ($0, p) }
        guard t != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let c = cand else { return }
            armed = c.t
            hint.show(c.t.rect)
        }
        armSoon = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Settings.dropHold, execute: work)
    }

    func endAim() -> Target? {
        armSoon?.cancel()
        armSoon = nil
        defer { armed = nil; cand = nil; hint.show(nil) }
        return armed
    }

    // byHand: dropped on a bar or sent there with a shortcut, so it stays even if it can't take the bar's size
    func join(_ w: Win, _ t: Target, byHand: Bool = true) {
        guard let tw = tracker.wins[t.win] else { return }
        let old = groups.group(of: t.win).flatMap { frames[$0.id] }
        remember(w)
        remember(tw)
        loose.remove(w.id)
        let before = groups.group(of: t.win)
        if let before, before.active != w.id { cameFrom[before.id] = before.active }
        guard let f0 = old ?? tw.frame, let g = groups.join(w.id, onto: t.win, at: t.index) else { return }
        if before == nil { cameFrom[g.id] = t.win }
        if byHand { own[w.id] = nil }
        show(g, at: roomy(f0))
        // until checkFitSoon() sees it at the bar's size
        if byHand, let b = frames[g.id], let r = w.frame, r.size != b.size {
            own[w.id] = CGRect(origin: b.origin, size: orig[w.id]?.size ?? r.size)
        }
        w.focus()
        checkFitSoon([w.id, tw.id], g)
        changed()
    }

    // the shown window dragged out with ⌥⌘ stays where it was dropped, a window of its
    // own again, and the bar shows the tab before it
    func pull(_ w: Win, from g: Group) {
        note("pulled \(w.id) (\(w.app?.localizedName ?? "?")) out of its bar")
        let shown = g.active == w.id
        groups.remove(w.id)
        loose.insert(w.id)
        orig[w.id] = nil
        own[w.id] = nil
        settle(g, shownLeft: shown)
    }

    // pull a tab out of its group; it follows the mouse until let go
    func tearOff(_ id: WinID) {
        guard let g = groups.group(of: id), let w = tracker.wins[id] else { return }
        let f = own[id] ?? frames[g.id] ?? w.frame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        let shown = g.active == id
        groups.remove(id)
        loose.insert(id)
        orig[id] = nil
        own[id] = nil
        settle(g, shownLeft: shown)
        let p = Display.mouse
        let grip = CGPoint(x: min(f.width / 2, 160), y: 14)
        place(w, CGRect(x: p.x - grip.x, y: p.y - grip.y, width: f.width, height: f.height))
        w.focus()
        tear = Tear(win: w, grip: grip)
    }

    private func tearMouse(_ t: MouseRoute.Kind, _ p: CGPoint) {
        guard let tr = tear else { return }
        switch t {
        case .drag:
            tr.win.move(to: CGPoint(x: p.x - tr.grip.x, y: p.y - tr.grip.y))
            aim(p, dragging: tr.win.id)
        case .up:
            tear = nil
            if let t = endAim() { join(tr.win, t) }
        case .down, .lost:
            break
        }
    }

    // MARK: putting windows in place

    func place(_ w: Win, _ r: CGRect) {
        parked.remove(w.id)
        if w.fullscreen { return }
        guard let f = w.frame else { w.setFrame(r); return }
        let sameSize = abs(f.width - r.width) < 1 && abs(f.height - r.height) < 1
        if sameSize, abs(f.minX - r.minX) < 1, abs(f.minY - r.minY) < 1 { return }
        // hidden tabs keep the bar's size, so showing one is only a move: resizing makes
        // big windows lay themselves out again, which is the slow part
        if sameSize { w.move(to: r.origin) } else { w.setFrame(r) }
    }

    // out of sight: past the bottom corner of its display with one point showing.
    // macOS won't let a window go fully off screen.
    func park(_ w: Win, near r: CGRect) {
        if w.fullscreen { return }
        guard let f = w.frame, let d = Display.at(CGPoint(x: r.midX, y: r.midY)) else { return }
        var p = CGPoint(x: d.frame.maxX - 1, y: d.frame.maxY - 1)
        // another display to the right: hide past the bottom left instead
        if Display.all.contains(where: { $0.uuid != d.uuid && $0.frame.contains(CGPoint(x: d.frame.maxX + 2, y: d.frame.maxY - 2)) }) {
            p.x = d.frame.minX - f.width + 1
        }
        if !parked.contains(w.id) { parkedAt[w.id] = Date() }
        parked.insert(w.id)
        if abs(f.minX - p.x) < 1 && abs(f.minY - p.y) < 1 { return }
        w.move(to: p)
    }

    // leave room for the bar between the window and the screen edge. the far edge stays where it
    // is: moving the window instead would cover the one tiled next to it
    func roomy(_ f: CGRect) -> CGRect {
        guard let d = Display.at(CGPoint(x: f.midX, y: f.midY)) else { return f }
        let v = d.visible, g = Self.stripGap
        switch Settings.side {
        case .top:
            let top = v.minY + Settings.stripHeight + g
            guard f.minY < top else { return f }
            return CGRect(x: f.minX, y: top, width: f.width, height: max(200, f.maxY - top))
        case .left:
            let left = v.minX + Settings.sideWidth + g
            guard f.minX < left else { return f }
            return CGRect(x: left, y: f.minY, width: max(300, f.maxX - left), height: f.height)
        case .right:
            let right = v.maxX - Settings.sideWidth - g
            guard f.maxX > right else { return f }
            return CGRect(x: f.minX, y: f.minY, width: max(300, right - f.minX), height: f.height)
        }
    }

    // the furthest the pointer may drag a window (or its bar-side edge) before the
    // window would run into its bar
    func wall(_ g: Grab, _ p: CGPoint) -> CGPoint {
        guard let d = Display.at(p) else { return p }
        let v = d.visible, gap = Self.stripGap
        var p = p
        switch Settings.side {
        case .top:
            guard g.moving || g.edges.contains(.top) else { return p }
            p.y = max(p.y, g.at.y + (v.minY + Settings.stripHeight + gap - g.start.minY))
        case .left:
            guard g.moving || g.edges.contains(.left) else { return p }
            p.x = max(p.x, g.at.x + (v.minX + Settings.sideWidth + gap - g.start.minX))
        case .right:
            guard g.moving || g.edges.contains(.right) else { return p }
            p.x = min(p.x, g.at.x + (v.maxX - Settings.sideWidth - gap - g.start.maxX))
        }
        return p
    }

    func setSide(_ side: Settings.Side) {
        Settings.side = side
        note("bar moves to the \(side.rawValue)")
        for g in groups.all {
            guard let f = frames[g.id] else { continue }
            show(g, at: roomy(f))
        }
        onChange?()
    }

    // a window filling a whole display: full screen, or a player that covers the screen
    // without macOS's full screen
    func covers(_ r: CGRect) -> Bool {
        Display.all.contains { r.insetBy(dx: -1, dy: -1).contains($0.frame) }
    }

    // as wide as a display and down to its bottom. with the menu bar kept in full screen
    // (Menu Bar › Automatically hide and show the menu bar: Never) a full screen window
    // stops under the menu bar, so it never covers its display: ask the app instead.
    func spans(_ r: CGRect) -> Bool {
        Display.all.contains { abs(r.minX - $0.frame.minX) < 2 && abs(r.maxX - $0.frame.maxX) < 2 && abs(r.maxY - $0.frame.maxY) < 2 }
    }

    // mostly on some display (a window left parked by a crash isn't)
    func visible(_ r: CGRect) -> Bool {
        let a = Display.all.reduce(0.0) { s, d in
            let i = r.intersection(d.frame)
            return s + (i.isNull ? 0 : i.width * i.height)
        }
        return a > r.width * r.height * 0.5
    }

    // every window that still exists, on any Space
    func existing() -> Set<WinID> {
        guard let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return Set(info.compactMap { $0[kCGWindowNumber as String] as? WinID })
    }

    func isOnScreen(_ id: WinID) -> Bool {
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]], let d = info.first else { return false }
        return d[kCGWindowIsOnscreen as String] as? Bool ?? false
    }

    func onScreen(unknown: ((pid_t) -> Void)? = nil) -> [WinID: CGRect] { listing(unknown: unknown).live }

    // the on-screen windows and their place in the stack, front first
    func listing(unknown: ((pid_t) -> Void)? = nil) -> (live: [WinID: CGRect], z: [WinID: Int]) {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return ([:], [:]) }
        var out: [WinID: CGRect] = [:], z: [WinID: Int] = [:]
        for d in info {
            guard (d[kCGWindowLayer as String] as? Int) == 0, let id = d[kCGWindowNumber as String] as? WinID, let r = bounds(d) else { continue }
            z[id] = z.count
            out[id] = r
            if let unknown, tracker.wins[id] == nil, r.height > 60, let pid = d[kCGWindowOwnerPID as String] as? pid_t { unknown(pid) }
        }
        return (out, z)
    }

    private func bounds(_ d: [String: Any]) -> CGRect? { Tracker.rect(d) }

    func icon(_ pid: pid_t) -> NSImage {
        if let i = icons[pid] { return i }
        let i = Apps.app(pid)?.icon ?? NSImage(named: NSImage.applicationIconName)!
        icons[pid] = i
        return i
    }

    // MARK: commands

    func command(_ c: String, n: Int? = nil) {
        note("command \(c)\(n.map { " \($0)" } ?? "")")
        switch c {
        case "next", "prev":
            if let g = currentGroup(), let to = groups.step(g.active, by: c == "next" ? 1 : -1) {
                switchTo(to, in: g)
            }
        case "tab":
            // like a browser: 1-8 by position, 9 is always the last tab
            if let n, let g = currentGroup(), n >= 1 {
                let i = n == 9 ? g.wins.count : n
                if i <= g.wins.count { switchTo(g.wins[i - 1], in: g) }
            }
        case "put":
            let front = Apps.front
            let shown = currentGroup().flatMap { tracker.wins[$0.active] }.flatMap { $0.pid == front ? $0 : nil }
            if let n, n >= 1, let w = focusedWin() ?? shown { put(w, at: n) }
        case "ungroup": ungroupAll()
        case "auto": setAuto(!Settings.autoTab)
        case "pause": setPaused(true)
        case "resume": setPaused(false)
        case "why": if let n { why(WinID(n)) }
        default: NSLog("reawm: unknown command \(c)")
        }
    }

    // `open reawm://why?n=<window number>`: every check that decides whether a window joins a bar, in the log
    func why(_ id: WinID) {
        guard let w = tracker.wins[id] else { note("why \(id): not tracked (its app didn't list it)"); return }
        let f = w.frame
        note("why \(id) (\(w.app?.localizedName ?? "?")): group \(groups.group(of: id) != nil) loose \(loose.contains(id)) parked \(parked.contains(id)) unfit \(unfit.contains(id)) own size \(own[id] != nil) excluded \(Settings.excluded.contains(w.bundle)) dynamic \(w.dynamic) minimized \(w.minimized) fullscreen \(w.fullscreen) on screen \(isOnScreen(id)) frame \(f.map { "\($0)" } ?? "none") visible \(f.map(visible) ?? false) stranded \(f.flatMap(stranded) != nil) tabbed display \(f.flatMap { Display.at(CGPoint(x: $0.midX, y: $0.midY)) }?.tabbed ?? false) eligible \(eligible(w))")
    }

    // ⌥⌘1-9: move a tab to that spot in its bar (9 is the end). a floating window
    // joins its display's bar there and shows.
    func put(_ w: Win, at n: Int) {
        if let g = groups.group(of: w.id) {
            groups.move(w.id, to: n == 9 ? g.wins.count - 1 : n - 1)
            note("moved \(w.id) to tab \(n)")
            glue(g)
            changed()
            return
        }
        guard !Settings.excluded.contains(w.bundle), let f = w.frame,
              let d = Display.at(CGPoint(x: f.midX, y: f.midY)),
              let g = home(homeKey(d)) ?? currentGroup() else { return }
        loose.remove(w.id)
        unfit.remove(w.id)
        note("put \(w.id) (\(w.app?.localizedName ?? "?")) into the bar at \(n)")
        join(w, Target(win: g.active, index: n == 9 ? nil : n - 1, rect: .zero))
    }

    // which bar a shortcut means, worked out from the app in front and our own state.
    // asking accessibility for the focused window is slow or empty in some apps
    // (Claude, being Electron), which made shortcuts fall through.
    func currentGroup() -> Group? {
        let pid = Apps.front
        if let g = groups.all.first(where: { tracker.wins[$0.active]?.pid == pid }) { return g }
        if let g = groups.all.first(where: { $0.wins.contains { tracker.wins[$0]?.pid == pid } }) { return g }
        if let id = lastGroup, let g = groups.all.first(where: { $0.id == id }) { return g }
        if let d = Display.at(Display.mouse), let g = home(homeKey(d)) { return g }
        return groups.all.first
    }

    // the shortcuts, seen before any app gets the key. returns whether we took it.
    // runs on the key tap's own thread: it reads only what's safe there and hands the command to the main thread
    nonisolated func shortcut(_ k: Int, _ flags: CGEventFlags, _ rep: Bool) -> Bool {
        guard !Settings.paused, barsUp.withLock({ $0 }) else { return false }
        let mods = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        let digit = Hotkeys.digits.firstIndex(of: k).map { $0 + 1 }
        var c: (String, Int?)?
        switch (mods, k) {
        case ([.maskAlternate], 48): c = ("next", nil)                        // ⌥⇥
        case ([.maskAlternate, .maskShift], 48): c = ("prev", nil)            // ⌥⇧⇥
        case ([.maskControl, .maskAlternate], 30): c = ("next", nil)          // ⌃⌥]
        case ([.maskControl, .maskAlternate], 33): c = ("prev", nil)          // ⌃⌥[
        case ([.maskAlternate], _) where digit != nil: c = ("tab", digit)     // ⌥1-9
        case ([.maskAlternate, .maskCommand], _) where digit != nil: c = ("put", digit)   // ⌥⌘1-9
        default: return false
        }
        guard let (cmd, n) = c else { return false }
        // holding ⌥⇥ keeps stepping; a held digit does it once
        if rep && cmd != "next" && cmd != "prev" { return true }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.command(cmd, n: n) } }
        return true
    }

    func focusedWin() -> Win? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.3)
        guard let app: AXUIElement = sys.get(kAXFocusedApplicationAttribute),
              let w: AXUIElement = app.get(kAXFocusedWindowAttribute), let id = w.winID else { return nil }
        return tracker.wins[id]
    }

    // every tab back where it was before it joined (hidden ones with no saved
    // spot come back stacked under the shown one)
    private func restoreAll() {
        for g in groups.all {
            let f = frames[g.id]
            for id in g.wins {
                guard let w = tracker.wins[id] else { continue }
                if let o = orig[id], visible(o) { place(w, o) } else if parked.contains(id), let f { place(w, own[id] ?? f) }
            }
            strips[g.id]?.orderOut(nil)
        }
    }

    func ungroupAll() {
        restoreAll()
        strips.removeAll()
        groups.clear()
        frames.removeAll()
        homes.removeAll()
        orig.removeAll()
        own.removeAll()
        loose.removeAll()
        late.removeAll()   // one of these joining later would pull every other window back in
        changed()
    }

    func setPaused(_ on: Bool) {
        Settings.paused = on
        if on {
            restoreAll()
        } else {
            groups.all.forEach { show($0, at: frames[$0.id]) }
            adoptAll()
        }
        onChange?()
    }

    func setAuto(_ on: Bool) {
        Settings.autoTab = on
        if on { adoptAll() } else { ungroupAll() }
        onChange?()
    }

    // a bar on a display that's switched off for tabs comes apart: its windows go back
    // where they were before they joined, or stay at the bar's spot
    func dissolve(_ g: Group) {
        note("bar \(g.id.uuidString.prefix(4)) comes apart, its display has no tabs")
        let f = frames[g.id]
        for id in g.wins {
            guard let w = tracker.wins[id] else { continue }
            if let o = orig[id], visible(o) { place(w, o) } else if let f { place(w, own[id] ?? f) }
            orig[id] = nil
            own[id] = nil
        }
        g.wins.forEach { groups.remove($0) }
        strips[g.id]?.orderOut(nil)
        strips[g.id] = nil
        frames[g.id] = nil
        homes = homes.filter { $0.value != g.id }
        changed()
    }

    // menu > Displays changed: bars leave displays that were switched off, and
    // displays switched on get theirs
    func applyDisplays() {
        for g in groups.all {
            guard let f = frames[g.id], let d = Display.at(CGPoint(x: f.midX, y: f.midY)), !d.tabbed else { continue }
            dissolve(g)
        }
        adoptAll()
    }

    // an app you've just said "no tabs" to: its windows leave their bars and go back where they were
    func release(bundle: String) {
        for w in tracker.wins.values where w.bundle == bundle {
            guard let g = groups.group(of: w.id) else { continue }
            let shown = g.active == w.id
            groups.remove(w.id)
            if let o = orig[w.id], visible(o) { place(w, o) } else if let f = frames[g.id] { place(w, own[w.id] ?? f) }
            orig[w.id] = nil
            own[w.id] = nil
            settle(g, shownLeft: shown)
        }
    }

    // on quit nothing should stay stuck in a corner. groups are kept for next launch.
    func releaseAll() {
        restoreAll()
        save()
    }

    func bindKeys() {
        keys.removeAll()
        let co = Hotkeys.ctrlOpt
        // ⌃⌥ + arrows never reach a hotkey while an AppKit app is in front, brackets do
        keys.add(30, co) { [weak self] in self?.command("next") }    // ]
        keys.add(33, co) { [weak self] in self?.command("prev") }    // [
        keys.add(48, Hotkeys.opt) { [weak self] in self?.command("next") }               // ⌥⇥
        keys.add(48, Hotkeys.optShift) { [weak self] in self?.command("prev") }          // ⌥⇧⇥
        for (i, k) in Hotkeys.digits.enumerated() {
            keys.add(k, Hotkeys.opt) { [weak self] in self?.command("tab", n: i + 1) }
            keys.add(k, Hotkeys.optCmd) { [weak self] in self?.command("put", n: i + 1) }
        }
    }

    // MARK: every window, automatically

    // a bar belongs to the Space its windows are on, which isn't always the one in front
    // (right after switching desktops, say)
    func homeKey(_ d: Display, _ id: WinID? = nil) -> String { "\(d.uuid)#\(id.flatMap(Spaces.of) ?? Spaces.current(d))" }

    func home(_ k: String) -> Group? {
        homes[k].flatMap { id in groups.all.first { $0.id == id } }
    }

    // a fresh bar fills the display, like a browser window
    func homeFrame(_ d: Display) -> CGRect {
        roomy(d.visible.insetBy(dx: 6, dy: 6))
    }

    func remember(_ w: Win) {
        if orig[w.id] == nil, let f = w.frame, visible(f) { orig[w.id] = f }
    }

    func eligible(_ w: Win) -> Bool {
        !Settings.excluded.contains(w.bundle) && !loose.contains(w.id) && !unfit.contains(w.id) && groups.group(of: w.id) == nil
            && w.dynamic && !w.minimized && !w.fullscreen && isOnScreen(w.id) && (w.frame.map(visible) ?? false)
            && (w.frame.flatMap { Display.at(CGPoint(x: $0.midX, y: $0.midY)) }?.tabbed ?? false)
    }

    // new windows settle their size, spot and buttons first, so look a few times.
    // one that still can't join floats, and lookAtLate() comes back to it.
    func adoptSoon(_ w: Win, tries: Int = 4) {
        guard ready else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (tries == 4 ? 0.1 : 0.3)) { [weak self] in
            guard let self, tracker.wins[w.id] != nil, groups.group(of: w.id) == nil else { return }
            if held { adoptSoon(w, tries: tries); return }
            if !parked.contains(w.id), let f = w.frame, let d = stranded(f) {
                rescue(w, on: d)
                adoptSoon(w, tries: 3)   // once it has taken its new spot
                return
            }
            if eligible(w) { adopt(w); return }
            if tries > 1 { adoptSoon(w, tries: tries - 1); return }
            // on a display with tabs off it isn't floating by choice: it joins once tabs are back on
            guard late[w.id] == nil, !loose.contains(w.id), !unfit.contains(w.id),
                  w.frame.flatMap({ Display.at(CGPoint(x: $0.midX, y: $0.midY)) })?.tabbed ?? true else { return }
            note("window \(w.id) (\(w.app?.localizedName ?? "?")) floats, it can't join yet")
            late[w.id] = (Date().addingTimeInterval(1), 1)
        }
    }

    // Electron apps can take many seconds to give a window its buttons. settings windows never
    // get theirs, and asking an app that hangs stops everything until it times out, so each
    // look waits longer than the one before, up to every 10 minutes
    func lookAtLate(_ live: [WinID: CGRect]) {
        guard Settings.autoTab, tear == nil, !windowDrag else { return }
        for (id, l) in late {
            guard let w = tracker.wins[id], groups.group(of: id) == nil else { late[id] = nil; continue }
            let now = Date()
            guard now >= l.at, live[id] != nil else { continue }
            if eligible(w) {
                late[id] = nil
                adopt(w)
                continue
            }
            let wait = min(l.wait * (Date().timeIntervalSince(now) > 0.5 ? 4 : 1.5), 600)
            late[id] = (Date().addingTimeInterval(wait), wait)
        }
    }

    // only a sliver of it on any display: where its tab was hidden when its app quit (a restart,
    // ⌘Q on an app whose tab was hidden). apps save that spot and open there next time.
    func stranded(_ r: CGRect) -> Display? {
        guard r.width > 40, r.height > 40 else { return nil }
        var hit: Display?
        for d in Display.all {
            let i = r.intersection(d.frame)
            guard !i.isNull, i.width > 0, i.height > 0 else { continue }
            if min(i.width, i.height) > 2 { return nil }
            hit = d
        }
        return hit
    }

    // back where its display's bar shows windows, so it can join (or float on screen)
    func rescue(_ w: Win, on d: Display) {
        note("\(w.id) (\(w.app?.localizedName ?? "?")) opened in the corner where its tab was hidden, bringing it back")
        loose.remove(w.id)
        let f = home(homeKey(d, w.id)).flatMap { frames[$0.id] } ?? homeFrame(d)
        w.setFrame(f)
    }

    // a new window opens in its display's bar right after the shown tab, and takes over
    func adopt(_ w: Win) {
        guard Settings.autoTab, !Settings.paused, ready, tear == nil, !windowDrag, tracker.wins[w.id] != nil,
              eligible(w), let f = w.frame, let d = Display.at(CGPoint(x: f.midX, y: f.midY)) else { return }
        guard let g = home(homeKey(d, w.id)) else { adoptAll(); return }
        // a window its app opened in the background joins as a hidden tab, like a browser
        // tab opened in the background, instead of taking over the bar
        let front = Apps.front == w.pid
        note("new window \(w.id) (\(w.app?.localizedName ?? "?")) joins the bar\(front ? "" : " behind the shown tab")")
        remember(w)
        if front { cameFrom[g.id] = g.active }
        groups.open(w.id, after: g.active, select: front)
        quietUntil = Date().addingTimeInterval(0.35)
        show(g, at: frames[g.id])
        if !front, let f = frames[g.id] {
            var sz = f.size   // so it's ready to show, and the size check below has something to check
            if let v = AXValueCreate(.cgSize, &sz) { w.el.set(kAXSizeAttribute, v) }
        }
        checkFitSoon([w.id], g)
        changed()
    }

    // every window on screen joins its display's bar. whatever is in front stays shown.
    func adoptAll() {
        guard Settings.autoTab, !Settings.paused, ready, tear == nil, !windowDrag else { return }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        let order = info.compactMap { d -> Win? in
            guard (d[kCGWindowLayer as String] as? Int) == 0, let id = d[kCGWindowNumber as String] as? WinID else { return nil }
            return tracker.wins[id]
        }.filter(eligible)
        for d in Display.all where d.tabbed {
            let ws = order.filter { w in w.frame.map { d.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false }
            guard !ws.isEmpty else { continue }
            let k = homeKey(d)
            var g = home(k)
            if g == nil, ws.count >= 2 {
                remember(ws[0])
                remember(ws[1])
                g = groups.join(ws[1].id, onto: ws[0].id, select: false)
                if let g {
                    homes[k] = g.id
                    frames[g.id] = homeFrame(d)
                }
            }
            guard let g else { continue }
            for w in ws where groups.group(of: w.id) == nil {
                remember(w)
                groups.join(w.id, onto: g.active, select: false)
            }
            show(g, at: frames[g.id])
            // hidden tabs take the bar's size now, so ones that can't are found right away
            if let f = frames[g.id] {
                for w in ws where w.id != g.active && parked.contains(w.id) {
                    var sz = f.size
                    if let v = AXValueCreate(.cgSize, &sz) { w.el.set(kAXSizeAttribute, v) }
                }
            }
            checkFitSoon(ws.map(\.id), g)
        }
        changed()
    }

    // windows that can't take the bar's size (fixed-size settings windows and the
    // like) don't belong in a bar: they go back where they were and stay out.
    // ones put in by hand stay, at the size they came with
    func checkFitSoon(_ ids: [WinID], _ g: Group, last: Bool = false) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (last ? 1.5 : 0.3)) { [weak self] in
            guard let self, let f = frames[g.id] else { return }
            for id in ids {
                guard groups.group(of: id) === g, let w = tracker.wins[id], let r = w.frame else { continue }
                // a side that reached the bar's size, or at least moved toward it, is fine:
                // a video keeps its aspect ratio but still grows both ways. a settings
                // window whose width can't change at all can't live in a bar.
                let before = orig[id]?.size ?? r.size
                let wide = abs(r.width - f.width) <= 40 || abs(r.width - before.width) > 40
                let tall = abs(r.height - f.height) <= 40 || abs(r.height - before.height) > 40
                if wide && tall { own[id] = nil; continue }
                // it hasn't changed at all: a slow app may still be on its way to that size
                if !last, abs(r.width - before.width) < 2, abs(r.height - before.height) < 2 { checkFitSoon([id], g, last: true); continue }
                if own[id] != nil {
                    note("\(id) (\(w.app?.localizedName ?? "?")) can't be \(Int(f.width))x\(Int(f.height)), keeps its own size in the bar")
                    if g.active == id { show(g) }
                    continue
                }
                note("\(id) (\(w.app?.localizedName ?? "?")) can't be \(Int(f.width))x\(Int(f.height)), stays out of the bar")
                let shown = g.active == id
                groups.remove(id)
                unfit.insert(id)
                if let o = orig[id], visible(o) { place(w, o) } else { place(w, CGRect(origin: f.origin, size: r.size)) }
                orig[id] = nil
                settle(g, shownLeft: shown)
            }
        }
    }

    // MARK: saving

    struct State: Codable {
        var groups: Groups
        var frames: [UUID: CGRect]
        var homes: [String: UUID]?
        var orig: [WinID: CGRect]?
        var loose: [WinID]?
        var own: [WinID: CGRect]?
    }

    static var stateURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("reawm")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.json")
    }

    func load() {
        guard let data = try? Data(contentsOf: Self.stateURL),
              let s = try? JSONDecoder().decode(State.self, from: data) else { return }
        groups = s.groups
        frames = s.frames
        homes = s.homes ?? [:]
        orig = s.orig ?? [:]
        loose = Set(s.loose ?? [])
        own = s.own ?? [:]
    }

    func changed() {
        let up = !groups.all.isEmpty
        barsUp.withLock { $0 = up }
        saveSoon?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.save() }
        saveSoon = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
        onChange?()
    }

    func save() {
        let live = Set(groups.all.map(\.id))
        let known = existing()
        let s = State(groups: groups, frames: frames.filter { live.contains($0.key) },
                      homes: homes.filter { live.contains($0.value) },
                      orig: orig.filter { known.contains($0.key) }, loose: loose.filter { known.contains($0) }.sorted(),
                      own: own.filter { known.contains($0.key) })
        guard let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: Self.stateURL, options: .atomic)
    }
}

// what reawm did and why, for when something looks wrong. ~/Library/Logs/reawm.log, kept small.
func note(_ s: String) {
    let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/reawm.log")
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    let line = Data("\(f.string(from: Date())) \(s)\n".utf8)
    if let h = try? FileHandle(forWritingTo: url) {
        if (try? h.seekToEnd()) ?? 0 > 512_000 { try? h.truncate(atOffset: 0) }
        try? h.write(contentsOf: line)
        try? h.close()
    } else {
        try? line.write(to: url)
    }
}
