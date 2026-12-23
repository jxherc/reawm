import XCTest
@testable import Core

final class MouseRouteTests: XCTestCase {
    let main = DispatchQueue(label: "stands in for the main thread")
    let win = CGRect(x: 0, y: 0, width: 800, height: 600)
    let keys: CGEventFlags = [.maskAlternate, .maskCommand]
    var now = CGRect.zero   // where the window is, as the window server would say
    var mine = false
    var got: [String] = []
    var frames: [CGRect?] = []

    func route() -> MouseRoute {
        now = win
        return MouseRoute(on: main, every: 0, pullKeys: keys,
                          hit: { [self] _ in .init(id: 7, frame: win, mine: mine) },
                          frame: { [self] _ in now },
                          handle: { [self] k, p, f, _, moved in
            got.append("\(k)")
            frames.append(moved)
            if k == .down { return (nil, f.contains(keys) ? keys : []) }
            return k == .drag ? (CGPoint(x: p.x, y: 40), []) : (nil, [])
        })
    }

    // the main thread waits a second on an app that doesn't answer
    func stall() { main.async { Thread.sleep(forTimeInterval: 1) } }

    func testHeldClickNeverWaitsForABusyApp() {
        let r = route()
        stall()
        let t = Date()
        _ = r.send(.down, .zero, [])
        for i in 1...200 { XCTAssertNil(r.send(.drag, CGPoint(x: i, y: 0), []).0) }
        _ = r.send(.up, CGPoint(x: 200, y: 0), [])
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)
        main.sync {}
        XCTAssertEqual(got, ["down", "up"])
    }

    func testLettingGoOfADraggedWindowDoesntWaitEither() {
        let r = route()
        _ = r.send(.down, .zero, [])
        now.origin.x = 5
        _ = r.send(.drag, CGPoint(x: 5, y: 0), [])
        stall()
        let t = Date()
        _ = r.send(.up, CGPoint(x: 5, y: 0), [])
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)
        main.sync {}
        XCTAssertEqual(got, ["down", "drag", "up"])
    }

    func testDraggedWindowStillStopsAtTheBar() {
        let r = route()
        _ = r.send(.down, .zero, [])
        XCTAssertNil(r.send(.drag, CGPoint(x: 1, y: 9), []).0)
        now.origin.y = 9
        XCTAssertEqual(r.send(.drag, CGPoint(x: 2, y: 9), []).0, CGPoint(x: 2, y: 40))
        XCTAssertEqual(r.send(.drag, CGPoint(x: 3, y: 9), []).0, CGPoint(x: 3, y: 40))
        XCTAssertEqual(got, ["down", "drag", "drag"])
        XCTAssertEqual(frames[1], now)
    }

    func testPullKeysComeOffTheWholeDrag() {
        let r = route()
        XCTAssertEqual(r.send(.down, .zero, keys).1, keys)
        XCTAssertEqual(r.send(.drag, CGPoint(x: 1, y: 0), keys).1, keys)
        XCTAssertEqual(r.send(.up, CGPoint(x: 1, y: 0), keys).1, keys)
        XCTAssertEqual(r.send(.down, .zero, []).1, [])
        XCTAssertEqual(r.send(.drag, CGPoint(x: 1, y: 0), []).1, [])
    }

    func testOwnBarGetsEveryDrag() {
        mine = true
        let r = route()
        _ = r.send(.down, .zero, [])
        for i in 1...3 { _ = r.send(.drag, CGPoint(x: i, y: 0), []) }
        _ = r.send(.up, .zero, [])
        main.sync {}
        XCTAssertEqual(got, ["down", "drag", "drag", "drag", "up"])
    }

    func testDragWithNoPressIsLeftAlone() {
        let r = route()
        XCTAssertNil(r.send(.drag, .zero, []).0)
        _ = r.send(.up, .zero, [])
        main.sync {}
        XCTAssertEqual(got, [])
    }
}
