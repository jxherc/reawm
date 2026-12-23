import CoreGraphics
import Foundation

// every click on the mac passes through reawm before its app gets it, so it can't wait for
// anything it doesn't have to. the main thread asks apps about their windows, and a busy one
// takes up to seconds to answer: that held back the release of a click, and a game kept
// digging. this runs on the tap's own thread and only waits for the main thread when its
// answer changes the event: a window really being dragged, the pull keys, or reawm's own bar.
public final class MouseRoute {
    public enum Kind { case down, drag, up, lost }

    // the window under a press, from the window server, which never asks the app
    public struct Hit {
        public var id: WinID
        public var frame: CGRect
        public var mine: Bool   // one of reawm's own

        public init(id: WinID, frame: CGRect, mine: Bool) {
            self.id = id
            self.frame = frame
            self.mine = mine
        }
    }

    // a window as the window server lists it
    public struct Listed {
        public var id: WinID
        public var frame: CGRect
        public var layer: Int
        public var pid: pid_t

        public init(id: WinID, frame: CGRect, layer: Int, pid: pid_t) {
            self.id = id
            self.frame = frame
            self.layer = layer
            self.pid = pid
        }
    }

    // the window a press is on, from the window server's list (front to back). reawm only
    // handles layer 0 windows, and most of what sits on other layers lets a click through:
    // the dock and notification centre keep a sheet over the whole screen. so those are
    // looked past, except a window of the app in front: a full screen game is on layer 25,
    // and a press in it isn't on whatever is behind it. front is 0 when it isn't known.
    public static func under(_ p: CGPoint, in list: [Listed], front: pid_t, me: pid_t) -> Hit? {
        for w in list where w.frame.contains(p) {
            if w.layer == 0 { return Hit(id: w.id, frame: w.frame, mine: w.pid == me) }
            if w.pid == front, w.pid != me { return nil }
        }
        return nil
    }

    // where the event should land instead, and the modifier keys to take off it
    public typealias Answer = (CGPoint?, CGEventFlags)
    public typealias Handle = (Kind, CGPoint, CGEventFlags, Hit?, CGRect?) -> Answer

    private let queue: DispatchQueue
    private let every: TimeInterval
    private let pullKeys: CGEventFlags
    private let hit: (CGPoint, pid_t) -> Hit?
    private let frame: (WinID) -> CGRect?
    private let handle: Handle

    private var press: Hit?
    private var moved = false
    private var strip: CGEventFlags = []
    private var looked: TimeInterval = 0

    // every: how often a held click checks whether its window is moving
    public init(on queue: DispatchQueue, every: TimeInterval = 0.008, pullKeys: CGEventFlags,
                hit: @escaping (CGPoint, pid_t) -> Hit?, frame: @escaping (WinID) -> CGRect?, handle: @escaping Handle) {
        self.queue = queue
        self.every = every
        self.pullKeys = pullKeys
        self.hit = hit
        self.frame = frame
        self.handle = handle
    }

    // front: the app in front, as the event says it (0 when it doesn't)
    public func send(_ k: Kind, _ p: CGPoint, _ f: CGEventFlags, front: pid_t = 0) -> Answer {
        switch k {
        case .down:
            let h = hit(p, front)
            press = h
            moved = false
            strip = []
            // with no window under the press there's nothing to pull, so nothing to ask
            guard f.contains(pullKeys), h != nil else {
                queue.async { [handle] in _ = handle(k, p, f, h, nil) }
                return (nil, [])
            }
            let a = queue.sync { handle(k, p, f, h, nil) }
            strip = a.1
            return a
        case .drag:
            guard let h = press else { return (nil, []) }
            if h.mine || moved { return queue.sync { handle(k, p, f, h, nil) } }
            let t = ProcessInfo.processInfo.systemUptime
            guard t - looked >= every else { return (nil, strip) }
            looked = t
            guard let now = frame(h.id), now != h.frame else { return (nil, strip) }
            moved = true
            return queue.sync { handle(k, p, f, h, now) }
        case .up:
            guard let h = press else { return (nil, []) }
            press = nil
            queue.async { [handle] in _ = handle(k, p, f, h, nil) }
            return (nil, strip)
        case .lost:
            return (nil, [])
        }
    }

    // macOS switches a tap off when it answers too slowly (the main thread was stuck during
    // a window drag), and what happened meanwhile went by unseen, a release maybe. so the
    // press is over as far as reawm knows, on both threads
    public func lost() {
        guard press != nil else { return }
        press = nil
        queue.async { [handle] in _ = handle(.lost, .zero, [], nil, nil) }
    }
}
