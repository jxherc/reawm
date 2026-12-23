import CoreGraphics
import Foundation

// every click on the mac passes through reawm before its app gets it, so it can't wait for
// anything it doesn't have to. the main thread asks apps about their windows, and a busy one
// takes up to seconds to answer: that held back the release of a click, and a game kept
// digging. this runs on the tap's own thread and only waits for the main thread when its
// answer changes the event: a window really being dragged, the pull keys, or reawm's own bar.
public final class MouseRoute {
    public enum Kind { case down, drag, up }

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

    // where the event should land instead, and the modifier keys to take off it
    public typealias Answer = (CGPoint?, CGEventFlags)
    public typealias Handle = (Kind, CGPoint, CGEventFlags, Hit?, CGRect?) -> Answer

    private let queue: DispatchQueue
    private let every: TimeInterval
    private let pullKeys: CGEventFlags
    private let hit: (CGPoint) -> Hit?
    private let frame: (WinID) -> CGRect?
    private let handle: Handle

    private var press: Hit?
    private var moved = false
    private var strip: CGEventFlags = []
    private var looked: TimeInterval = 0

    // every: how often a held click checks whether its window is moving
    public init(on queue: DispatchQueue, every: TimeInterval = 0.008, pullKeys: CGEventFlags,
                hit: @escaping (CGPoint) -> Hit?, frame: @escaping (WinID) -> CGRect?, handle: @escaping Handle) {
        self.queue = queue
        self.every = every
        self.pullKeys = pullKeys
        self.hit = hit
        self.frame = frame
        self.handle = handle
    }

    public func send(_ k: Kind, _ p: CGPoint, _ f: CGEventFlags) -> Answer {
        switch k {
        case .down:
            let h = hit(p)
            press = h
            moved = false
            strip = []
            guard f.contains(pullKeys) else {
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
        }
    }
}
