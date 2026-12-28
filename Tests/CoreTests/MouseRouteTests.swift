import XCTest
@testable import Core

final class MouseRouteTests: XCTestCase {
    let main = DispatchQueue(label: "stands in for the main thread")
    let win = CGRect(x: 0, y: 0, width: 800, height: 600)
    let keys: CGEventFlags = [.maskAlternate, .maskCommand]
    var now = CGRect.zero   // where the window is, as the window server would say
    var mine = false
    var nothing = false   // no window under the press
    var got: [String] = []
    var frames: [CGRect?] = []

    func route() -> MouseRoute {
        now = win
        return MouseRoute(on: main, every: 0, pullKeys: keys,
                          hit: { [self] _, _ in nothing ? nil : .init(id: 7, frame: win, mine: mine) },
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

    // ⌥⌘ held for something else, in a full screen game say: no window, so nothing to ask
    func testPullKeysOnNoWindowDontWait() {
        nothing = true
        let r = route()
        stall()
        let t = Date()
        XCTAssertEqual(r.send(.down, .zero, keys).1, [])
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)
        main.sync {}
        XCTAssertEqual(got, ["down"])
    }

    // macOS switches a slow tap off for a while. what happened meanwhile went by unseen,
    // a release maybe, so reawm can't go on as if the press were still held
    func testAPressLostWithTheTapIsDropped() {
        let r = route()
        _ = r.send(.down, .zero, [])
        now.origin.x = 5
        XCTAssertNotNil(r.send(.drag, CGPoint(x: 5, y: 0), []).0)
        r.lost()
        XCTAssertNil(r.send(.drag, CGPoint(x: 6, y: 0), []).0)
        _ = r.send(.up, CGPoint(x: 6, y: 0), [])
        main.sync {}
        XCTAssertEqual(got, ["down", "drag", "lost"])
    }

    func testLosingTheTapDoesntWaitEither() {
        let r = route()
        _ = r.send(.down, .zero, [])
        stall()
        let t = Date()
        r.lost()
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)
        main.sync {}
        XCTAssertEqual(got, ["down", "lost"])
    }

    func testLosingTheTapWithNothingHeldTellsNoOne() {
        let r = route()
        r.lost()
        _ = r.send(.down, .zero, [])
        _ = r.send(.up, .zero, [])
        r.lost()
        main.sync {}
        XCTAssertEqual(got, ["down", "up"])
    }

    // MARK: which window a press is on

    let game: pid_t = 500, other: pid_t = 600, me: pid_t = 700

    func listed(_ id: WinID, _ layer: Int, _ pid: pid_t, _ r: CGRect? = nil) -> MouseRoute.Listed {
        .init(id: id, frame: r ?? win, layer: layer, pid: pid)
    }

    func under(_ list: [MouseRoute.Listed], front: pid_t, at p: CGPoint = CGPoint(x: 10, y: 10)) -> WinID? {
        MouseRoute.under(p, in: list, front: front, me: me)?.id
    }

    // minecraft full screen is on layer 25: a press in it isn't on the launcher behind it
    func testAPressInAFullScreenGameIsNotOnTheWindowBehindIt() {
        XCTAssertNil(under([listed(9, 25, game), listed(7, 0, other)], front: game))
    }

    // nor on one of reawm's bars, which would send every drag of the held click to the main thread
    func testAPressInAFullScreenGameIsNotOnABarBehindIt() {
        XCTAssertNil(under([listed(9, 25, game), listed(3, 0, me)], front: game))
    }

    // the dock and notification centre keep a sheet over the whole screen that lets clicks through
    func testASheetOfAnAppThatIsntInFrontIsLookedPast() {
        XCTAssertEqual(under([listed(18, 20, other), listed(7, 0, game)], front: game), 7)
    }

    func testTheMenuBarsOwnerIsNeverInFront() {
        XCTAssertEqual(under([listed(1, 24, 88), listed(7, 0, game)], front: game), 7)
    }

    // reawm's hint floats over the window a drag is aimed at and takes no clicks
    func testReawmsOwnHintNeverHidesAWindow() {
        XCTAssertEqual(under([listed(4, 3, me), listed(7, 0, other)], front: me), 7)
    }

    func testTheFrontWindowOnLayerZeroWins() {
        let small = CGRect(x: 100, y: 100, width: 50, height: 50)
        let list = [listed(8, 0, other, small), listed(7, 0, game)]
        XCTAssertEqual(under(list, front: game, at: CGPoint(x: 110, y: 110)), 8)
        XCTAssertEqual(under(list, front: game), 7)
        XCTAssertNil(under(list, front: game, at: CGPoint(x: -1, y: 0)))
    }

    // older systems may not say which app is in front: then it's the first layer 0 window, as before
    func testWithNoAppKnownInFrontNothingHides() {
        XCTAssertEqual(under([listed(9, 25, game), listed(7, 0, other)], front: 0), 7)
    }

    func testABarIsMarkedAsReawmsOwn() {
        XCTAssertEqual(MouseRoute.under(CGPoint(x: 10, y: 10), in: [listed(3, 0, me)], front: game, me: me)?.mine, true)
        XCTAssertEqual(MouseRoute.under(CGPoint(x: 10, y: 10), in: [listed(7, 0, other)], front: game, me: me)?.mine, false)
    }

    func testThePressReachesTheWindowListWithTheAppInFront() {
        var asked: pid_t = -1
        let r = MouseRoute(on: main, pullKeys: keys, hit: { _, front in asked = front; return nil },
                           frame: { _ in nil }, handle: { _, _, _, _, _ in (nil, []) })
        _ = r.send(.down, .zero, [], front: game)
        XCTAssertEqual(asked, game)
    }
}
