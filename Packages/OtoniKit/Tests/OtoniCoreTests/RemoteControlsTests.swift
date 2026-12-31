import XCTest
import OtoniCore

final class RemoteControlsTests: XCTestCase {
    func testSessionShortcuts() throws {
        XCTAssertNil(SessionControls.workspace(11))
        XCTAssertEqual(SessionControls.workspace(10), .key(key: .character("0"), modifiers: [.superKey]))
        for text in ["", "line\n", "a\tb", "a\u{2028}b", String(repeating: "a", count: 4097)] {
            XCTAssertNil(SessionControls.passwordEvent(text))
        }
        XCTAssertEqual(SessionControls.passwordEvent("test"), .text("test", method: .type, submit: false))
        for step in [-1, 0, 1] {
            let msg = DesktopMessage.scrubApps(steps: step, focus: UUID())
            XCTAssertEqual(try OtoniCoding.decode(DesktopMessage.self, from: OtoniCoding.encode(msg)), msg)
        }
    }

    func testOmarchyKeyboardPlatform() throws {
        var info = HostInfo(hostName: "Home", displays: [], chatGPTInstalled: false,
                            permissions: .init(screenRecording: true, accessibility: true))
        XCTAssertFalse(info.isOmarchy)
        info.keyboardPlatform = "omarchy"
        XCTAssertTrue(try OtoniCoding.decode(HostInfo.self, from: OtoniCoding.encode(info)).isOmarchy)
        XCTAssertEqual(RemoteKey.spotlight.event(omarchy: true), .key(key: .named(.space), modifiers: [.superKey]))
        XCTAssertEqual(RemoteKey.copy.event(omarchy: true), .key(key: .character("c"), modifiers: [.control]))
        for key in RemoteKey.allCases { XCTAssertEqual(key.event(omarchy: false), key.event) }
    }

    func testHeldBackspaceAcceleratesThenDeletesWords() {
        var hold = BackspaceRepeat()
        for index in 0..<12 {
            let step = hold.next()
            XCTAssertEqual(step.delayMS, index == 0 ? 450 : (index < 5 ? 110 : 75))
            XCTAssertEqual(step.event, .key(key: .named(.delete), modifiers: []))
        }
        for _ in 0..<50 {
            let step = hold.next()
            XCTAssertEqual(step.delayMS, 250)
            XCTAssertEqual(step.event, .key(key: .named(.delete), modifiers: [.option]))
        }
        var nextHold = BackspaceRepeat()
        XCTAssertEqual(nextHold.next().delayMS, 450)
    }

    func testFocusWindowClipsAcrossDisplays() throws {
        let display = CGRect(x: -1600, y: 100, width: 1600, height: 1000)
        XCTAssertNil(WindowFocus.normalized(CGRect(x: 100, y: 200, width: 300, height: 240), on: display))
        let frame = CGRect(x: -800, y: 350, width: 900, height: 500)
        let rect = try XCTUnwrap(WindowFocus.normalized(frame, on: display))
        XCTAssertEqual(rect, CGRect(x: 0.5, y: 0.25, width: 0.5, height: 0.5))
        let message = SessionMessage.desktop(.windowBounds(token: UUID(), rect: WindowRegion(rect)))
        XCTAssertEqual(try JSONDecoder().decode(SessionMessage.self, from: JSONEncoder().encode(message)), message)
    }

    func testFocusWindowFitsAndPreservesTouchMapping() throws {
        let rect = CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.4)
        let desktop = CGSize(width: 1600, height: 1000)
        for viewport in [CGSize(width: 800, height: 650), CGSize(width: 800, height: 300)] {
            let crop = try XCTUnwrap(WindowFocus.layout(rect, desktop: desktop, viewport: viewport))
            XCTAssertEqual(crop.frame.midX, viewport.width / 2)
            XCTAssertEqual(crop.frame.midY, viewport.height / 2)
            XCTAssertEqual(crop.frame.width / crop.frame.height, 2, accuracy: 0.001)
            XCTAssertTrue(crop.frame.width == viewport.width || crop.frame.height == viewport.height)
            XCTAssertEqual((crop.offset.x + crop.frame.width / 2) / crop.content.width, rect.midX, accuracy: 0.001)
            XCTAssertEqual((crop.offset.y + crop.frame.height / 2) / crop.content.height, rect.midY, accuracy: 0.001)
        }
        XCTAssertFalse(WindowFocus.valid(.zero))
        XCTAssertFalse(WindowFocus.valid(CGRect(x: 0.9, y: 0, width: 0.2, height: 1)))
    }

    func testDesktopViewportAndWireMessages() throws {
        XCTAssertEqual(DesktopMessage.displaySize(CGSize(width: 800, height: 400), readable: true), CGSize(width: 1080, height: 540))
        XCTAssertEqual(DesktopMessage.displaySize(CGSize(width: 400, height: 800), readable: true), CGSize(width: 540, height: 1080))
        XCTAssertNil(DesktopMessage.displaySize(.zero))
        XCTAssertNil(DesktopMessage.displaySize(CGSize(width: CGFloat.infinity, height: 700)))
        XCTAssertEqual(DesktopMessage.displaySize(CGSize(width: 800, height: 600)), CGSize(width: 1440, height: 1080))
        XCTAssertEqual(DesktopMessage.displaySize(CGSize(width: 360, height: 720)), CGSize(width: 720, height: 1440))
        for item: DesktopMessage in [.launcher, .bringFront, .appIcons([UUID(): Data([1,2])]), .duoApps, .appChoices([UUID(): "Example"]), .openOnDuo(UUID()),
                                     .extend(width: 1200, height: 800), .focus(x: 0.1, y: 0.7), .samples(Data([0, 1])), .played, .speakers(false)] {
            let message = SessionMessage.desktop(item)
            XCTAssertEqual(try JSONDecoder().decode(SessionMessage.self, from: JSONEncoder().encode(message)), message)
        }
    }

    func testMovementScalesToDisplayAndClampsAtEdges() {
        var pad = RemotePointer()
        XCTAssertEqual(pad.move(dx: 25, dy: -25, width: 200, aspect: 2), .pointerMove(x: 0.625, y: 0.25))
        XCTAssertEqual(pad.move(dx: -500, dy: 500, width: 200, aspect: 2), .pointerMove(x: 0, y: 0.9999))
        XCTAssertEqual(pad.move(dx: 1, dy: 1, width: 0, aspect: 2), .pointerMove(x: 0, y: 0.9999))
    }

    func testRightClickTargetsVisiblePointer() {
        let pad = RemotePointer()
        XCTAssertEqual(pad.click(.right), [pad.position,
            .pointerButton(button: .right, down: true, x: 0.5, y: 0.5),
            .pointerButton(button: .right, down: false, x: 0.5, y: 0.5)])
    }

    func testDragReleasesOnceAtFinalLocation() {
        var pad = RemotePointer()
        XCTAssertEqual(pad.setDragging(true), [pad.position, .pointerButton(button: .left, down: true, x: 0.5, y: 0.5)])
        XCTAssertTrue(pad.setDragging(true).isEmpty)
        XCTAssertTrue(pad.click(.right).isEmpty)
        _ = pad.move(dx: 10, dy: 0, width: 40, aspect: 1)
        XCTAssertEqual(pad.setDragging(false), [.pointerButton(button: .left, down: false, x: 0.75, y: 0.5)])
        XCTAssertTrue(pad.setDragging(false).isEmpty)
    }

    func testShortcutModifiersAndWireRoundTrip() throws {
        XCTAssertEqual(RemoteKey.skyfall.event, .key(key: .named(.space), modifiers: [.control]))
        XCTAssertEqual(RemoteKey.redo.event, .key(key: .character("z"), modifiers: [.command, .shift]))
        XCTAssertEqual(RemoteKey.enter.event, .key(key: .named(.return), modifiers: []))
        for key in RemoteKey.allCases {
            let data = try JSONEncoder().encode(key.event)
            XCTAssertEqual(try JSONDecoder().decode(InputEvent.self, from: data), key.event)
        }
    }
}

extension RemoteControlsTests {
    func testShortcutPinsAreStableAndNeverDuplicateKeys() {
        for profile in KeyProfile.allCases {
            let keys = profile.keys(pinned: "save,enter,save,unknown")
            XCTAssertEqual(Array(keys.prefix(2)), [.save, .enter])
            XCTAssertEqual(keys.count, RemoteKey.allCases.count)
            XCTAssertEqual(Set(keys), Set(RemoteKey.allCases))
        }
        XCTAssertEqual(KeyProfile.terminal.keys(pinned: "").first, .escape)
        XCTAssertEqual(RemoteKey.interrupt.event, .key(key: .character("c"), modifiers: [.control]))
    }
}

extension RemoteControlsTests {
    func testTrackpadContinuesFromDirectTapWithoutClickingOnMove() {
        var pointer = RemotePointer()
        pointer.place(x: 0.25, y: 0.75)
        XCTAssertEqual(pointer.move(dx: 50, dy: -25, width: 400, aspect: 2),
                       .pointerMove(x: 0.375, y: 0.625))
        XCTAssertEqual(pointer.click(.left), [pointer.position,
            .pointerButton(button: .left, down: true, x: 0.375, y: 0.625),
            .pointerButton(button: .left, down: false, x: 0.375, y: 0.625)])
        pointer.place(x: -1, y: 1.2)
        pointer.place(x: .nan, y: 0)
        XCTAssertEqual(pointer.position, .pointerMove(x: 0, y: 0.9999))
    }
}

extension RemoteControlsTests {
    func testCompletionKeysAreIndependentAndControlIsOneShot() {
        var keys = QuickKeyState()
        XCTAssertEqual(keys.take(.named(.tab)), RemoteKey.tab.event)
        XCTAssertEqual(keys.take(.named(.return)), RemoteKey.enter.event)
        keys.control = true
        XCTAssertEqual(keys.take(.character("c")), RemoteKey.interrupt.event)
        XCTAssertFalse(keys.control)
        XCTAssertEqual(keys.take(.named(.escape)), RemoteKey.escape.event)
        keys.control = true
        XCTAssertEqual(keys.take(.named(.tab)), .key(key: .named(.tab), modifiers: [.control]))
        XCTAssertEqual(keys.take(.named(.return)), RemoteKey.enter.event)
    }
}

extension RemoteControlsTests {
    func testLaptopKeyboardModifiersAndSymbols() {
        var keys = LaptopKeys()
        keys.toggle(.command)
        keys.toggle(.shift)
        XCTAssertEqual(keys.label("p"), "P")
        XCTAssertEqual(keys.press(.character("p")), RemoteKey.palette.event)
        XCTAssertEqual(keys.press(.named(.tab)), RemoteKey.tab.event)
        keys.toggle(.control)
        keys.toggle(.control)
        XCTAssertEqual(keys.press(.named(.return)), RemoteKey.enter.event)
        keys.toggle(.shift)
        XCTAssertEqual(keys.label("["), "{")
        XCTAssertEqual(keys.label("/"), "?")
        XCTAssertEqual(keys.press(.character("/")), .key(key: .character("/"), modifiers: [.shift]))
        XCTAssertEqual(keys.label("/"), "/")
    }
}

extension RemoteControlsTests {
    func testZoomCentersTracksAndClamps() {
        func offset(_ x: CGFloat, _ center: Bool = false) -> CGFloat {
            PointerViewport.offset(pointer: x, content: 1000, viewport: 400, current: 200, center: center)
        }
        XCTAssertEqual(offset(0.5, true), 300)
        XCTAssertEqual(offset(0.5), 200)
        XCTAssertEqual(offset(0.2), 120)
        XCTAssertEqual(offset(0.9), 580)
        XCTAssertEqual(offset(1), 600)
        XCTAssertEqual(offset(0), 0)
        XCTAssertEqual(PointerViewport.offset(pointer: 1, content: 300, viewport: 400, current: 0, center: true), -50)
    }

    func testDuoLayoutsPersistAndSelectOnlyOneTrackpad() {
        for layout in LaptopLayout.allCases {
            XCTAssertEqual(LaptopLayout(rawValue: layout.rawValue), layout)
        }
        XCTAssertEqual(LaptopLayout.allCases.filter(\.hasPad), [.left, .right])
    }
}

extension RemoteControlsTests {
    func testFlatKeyboardReservesRoomForDesktop() {
        XCTAssertNil(FlatKeyboard.height(in: CGSize(width: 390, height: 844)))
        XCTAssertNil(FlatKeyboard.height(in: CGSize(width: 844, height: 390)))
        XCTAssertEqual(FlatKeyboard.height(in: CGSize(width: 540, height: 440)), 236)
        XCTAssertEqual(FlatKeyboard.height(in: CGSize(width: 720, height: 600)), 276)
        XCTAssertEqual(FlatKeyboard.height(in: CGSize(width: 900, height: 1024)), 330)
    }
}

extension RemoteControlsTests {
    func testSwipeTrailRoundsCornersWithoutMovingFingerOrChangingInput() {
        let raw = [CGPoint.zero, CGPoint(x: 48, y: 0), CGPoint(x: 48, y: 48)]
        let dense = [raw[0], CGPoint(x: 24, y: 0), raw[1], raw[1], raw[2]]
        let trail = SwipeTrail.points(raw)
        XCTAssertEqual(trail, SwipeTrail.points(dense))
        XCTAssertEqual(trail.first, raw.first)
        XCTAssertEqual(trail.last, raw.last)
        XCTAssertEqual(trail[4], CGPoint(x: 45, y: 3))
        XCTAssertEqual(raw[1], CGPoint(x: 48, y: 0))
    }

    func testSwipeTrailIsBoundedAndHandlesStationaryTouches() {
        XCTAssertTrue(SwipeTrail.points([]).isEmpty)
        XCTAssertEqual(SwipeTrail.points([.zero, .zero]), [.zero])
        let trail = SwipeTrail.points([.zero, CGPoint(x: 1000, y: 0)])
        XCTAssertEqual(trail.count, 19)
        XCTAssertEqual(trail.first, CGPoint(x: 784, y: 0))
        XCTAssertEqual(trail.last, CGPoint(x: 1000, y: 0))
    }

    func testSwipeMatchesPathAcrossUnevenRowsAndRepeatedLetters() {
        let lexicon = SwipeLexicon(words: "help hold hero hello world word work code cope")
        for inset: CGFloat in [0, 38] {
            var centers = [Character: CGPoint]()
            for (row, keys) in ["qwertyuiop","asdfghjkl","zxcvbnm"].enumerated() {
                for (index, ch) in keys.enumerated() {
                    centers[ch] = CGPoint(x: CGFloat(index) * 40 + (row == 0 ? inset : 0), y: CGFloat(row) * 53)
                }
            }
            for word in ["hello","world","code"] {
                var stroke = word.map { centers[$0]! }
                stroke[0].x += 6
                stroke.insert(stroke[0], at: 1)
                XCTAssertEqual(lexicon.match(stroke, centers: centers, unit: 40), word)
            }
            XCTAssertNil(lexicon.match([.zero,.zero], centers: centers, unit: 40))
            XCTAssertNil(lexicon.match([.zero,CGPoint(x: 999, y: 999)], centers: centers, unit: 40))
        }
    }
}

extension RemoteControlsTests {
    func testDesktopSwipeIntent() {
        XCTAssertEqual(DesktopGesture.resolve(dx: -90, dy: 12)?.shortcut, .key(key: .named(.right), modifiers: [.control]))
        XCTAssertEqual(DesktopGesture.resolve(dx: 80, dy: 0)?.shortcut, .key(key: .named(.left), modifiers: [.control]))
        XCTAssertEqual(DesktopGesture.resolve(dx: 0, dy: -80), .keyboard)
        XCTAssertNil(DesktopGesture.resolve(dx: 70, dy: 65))
        XCTAssertNil(DesktopGesture.resolve(dx: 8, dy: -6))
    }

    func testDockCustomization() {
        let new = DockShortcuts.toggle(.paste, in: "tab,enter,enter,invalid")
        XCTAssertEqual(DockShortcuts.keys(new), [.paste, .tab, .enter])
        XCTAssertEqual(DockShortcuts.toggle(.paste, in: new), "tab,enter")
    }
}
