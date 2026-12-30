import XCTest
@testable import Foldside

/// Covers the pieces the Screen Sharing change adds that don't need a live server:
/// the protocol abstraction, host migration, the capability check and input mapping.
final class BackendTests: XCTestCase {

    // MARK: Host migration

    func testOldHostDecodesAsMoonlight() throws {
        // A library entry saved before Screen Sharing existed has no `backend` field.
        let json = """
        {"id":"\(UUID().uuidString)","name":"Mac","host":"100.83.17.80","port":47989}
        """.data(using: .utf8)!
        let c = try JSONDecoder().decode(Connection.self, from: json)
        XCTAssertEqual(c.backend, .moonlight)
        XCTAssertEqual(c.screenSharingPort, 5900)
        XCTAssertEqual(c.port, 47989) // existing Sunshine data untouched
    }

    func testBackendRoundTrips() throws {
        var c = Connection()
        c.host = "100.83.17.80"
        c.backend = .screenSharing
        let data = try JSONEncoder().encode(c)
        let back = try JSONDecoder().decode(Connection.self, from: data)
        XCTAssertEqual(back.backend, .screenSharing)
    }

    func testScreenSharingEndpointDefaultsTo5900() {
        var c = Connection()
        c.host = "100.83.17.80"
        XCTAssertEqual(c.screenSharingEndpoint.port, 5900)
        XCTAssertEqual(c.endpoint.port, 47989) // Moonlight endpoint unchanged
        c.host = "mac.example:5901" // an explicit port still wins
        XCTAssertEqual(c.screenSharingEndpoint.host, "mac.example")
        XCTAssertEqual(c.screenSharingEndpoint.port, 5901)
    }

    // MARK: Capability check

    func testCapabilityIsSingleSource() {
        XCTAssertTrue(RemoteCapability.canChooseBackend)
        XCTAssertEqual(RemoteCapability.resolvedBackend(for: .screenSharing), .screenSharing)
        XCTAssertEqual(RemoteCapability.resolvedBackend(for: .moonlight), .moonlight)
    }

    // MARK: Input mapping

    func testKeyMapModifiersUseMacMapping() {
        // Win → Command (Super), Alt → Option (Alt), and the core modifiers.
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.lwin), 0xFFEB)  // Super_L (Command)
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.rwin), 0xFFEC)  // Super_R
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.lalt), 0xFFE9)  // Alt_L (Option)
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.lctrl), 0xFFE3) // Control_L
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.lshift), 0xFFE1) // Shift_L
    }

    func testKeyMapLettersAndSpecials() {
        XCTAssertEqual(VNCKeyMap.keysym(for: 0x1E), 0x61)             // 'a' key → 'a'
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.enter), 0xFF0D) // Return
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.space), 0x20)
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.left), 0xFF51)
        XCTAssertEqual(VNCKeyMap.keysym(for: Scancode.function(5)), 0xFFC2) // F5
        XCTAssertNil(VNCKeyMap.keysym(for: 0x0FFF))                   // unknown → dropped
    }

    func testKeyMapTypedScalars() {
        XCTAssertEqual(VNCKeyMap.keysym(for: Unicode.Scalar(UInt8(ascii: "A"))), 0x41) // Latin-1 == codepoint
        XCTAssertEqual(VNCKeyMap.keysym(for: Unicode.Scalar(UInt8(10))), 0xFF0D)       // newline → Return
        XCTAssertEqual(VNCKeyMap.keysym(for: Unicode.Scalar(UInt8(9))), 0xFF09)        // tab → Tab
        XCTAssertEqual(VNCKeyMap.keysym(for: Unicode.Scalar(UInt32(0x20AC))!), 0x0100_20AC) // € → Unicode keysym
    }

    // MARK: My shortcuts

    func testKeyShortcutRoundTrips() throws {
        let s = KeyShortcut(name: "Reopen tab", modifiers: [Scancode.lctrl, Scancode.lshift], key: 0x14)
        let data = try JSONEncoder().encode([s])
        let back = try JSONDecoder().decode([KeyShortcut].self, from: data)
        XCTAssertEqual(back, [s])
        XCTAssertEqual(back.first?.id, s.id)
    }

    func testKeyShortcutLabel() {
        // Modifiers read in a fixed order, however they were stored.
        XCTAssertEqual(KeyShortcut(name: "", modifiers: [Scancode.lshift, Scancode.lctrl], key: 0x14).label, "Ctrl+Shift+T")
        XCTAssertEqual(KeyShortcut(name: "", modifiers: [Scancode.lshift, Scancode.lwin], key: 0x1F).label, "Win+Shift+S")
        XCTAssertEqual(KeyShortcut(name: "", modifiers: [Scancode.lalt], key: Scancode.function(4)).label, "Alt+F4")
        XCTAssertEqual(KeyShortcut(name: "", modifiers: [Scancode.lwin], key: Scancode.period).label, "Win+.")
        XCTAssertEqual(KeyShortcut(name: "", modifiers: [], key: Scancode.function(2)).label, "F2")
        // An unnamed shortcut shows its keys; a named one keeps its name.
        XCTAssertEqual(KeyShortcut(name: " ", modifiers: [Scancode.lctrl], key: Scancode.grave).displayName, "Ctrl+`")
        XCTAssertEqual(KeyShortcut(name: "Rename", modifiers: [], key: Scancode.function(2)).displayName, "Rename")
    }

    // MARK: Direct touch

    @MainActor
    func testViewPointMapsToNormalizedTouch() {
        // A 1920 × 1080 desktop drawn at half size, 40 pt in from the left and 100 pt down.
        let desktop = CGSize(width: 1920, height: 1080)
        let shown = CGRect(x: 40, y: 100, width: 960, height: 540)
        let centre = DesktopView.remotePoint(CGPoint(x: 520, y: 370), displayRect: shown, desktopSize: desktop)
        XCTAssertEqual(centre.x, 960, accuracy: 0.001)
        XCTAssertEqual(centre.y, 540, accuracy: 0.001)
        let n = DirectTouch.normalized(centre, in: desktop)
        XCTAssertEqual(n?.x ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(n?.y ?? -1, 0.5, accuracy: 0.0001)

        // The top-left corner is 0, 0; a finger outside the picture lands on its edge, inside 0…1.
        let corner = DesktopView.remotePoint(shown.origin, displayRect: shown, desktopSize: desktop)
        XCTAssertEqual(DirectTouch.normalized(corner, in: desktop), .zero)
        let outside = DesktopView.remotePoint(CGPoint(x: 5000, y: -50), displayRect: shown, desktopSize: desktop)
        let edge = DirectTouch.normalized(outside, in: desktop)
        XCTAssertEqual(edge?.y, 0)
        XCTAssertLessThanOrEqual(edge?.x ?? 2, 1)
        XCTAssertGreaterThan(edge?.x ?? 0, 0.99)

        // Nothing is sent before the desktop's size is known.
        XCTAssertNil(DirectTouch.normalized(CGPoint(x: 10, y: 10), in: .zero))
    }

    func testDirectTouchFallsBackWhenUnsupported() throws {
        XCTAssertEqual(InputMode.direct.resolved(directTouch: false), .touch)
        XCTAssertEqual(InputMode.direct.resolved(directTouch: true), .direct)
        XCTAssertEqual(InputMode.trackpad.resolved(directTouch: false), .trackpad)
        XCTAssertEqual(InputMode.available(directTouch: false), [.touch, .trackpad])
        XCTAssertEqual(InputMode.available(directTouch: true), [.touch, .trackpad, .direct])

        // The dock's button steps through whatever is available and wraps around.
        let all = InputMode.available(directTouch: true)
        XCTAssertEqual(InputMode.touch.next(in: all), .trackpad)
        XCTAssertEqual(InputMode.trackpad.next(in: all), .direct)
        XCTAssertEqual(InputMode.direct.next(in: all), .touch)
        XCTAssertEqual(InputMode.trackpad.next(in: InputMode.available(directTouch: false)), .touch)

        // A saved starting mode round-trips, and Screen Sharing never offers it.
        var c = Connection()
        c.defaultInputMode = .direct
        let back = try JSONDecoder().decode(Connection.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.defaultInputMode, .direct)
        c.backend = .screenSharing
        XCTAssertFalse(c.mayOfferDirectTouch)
    }

    @MainActor
    func testScreenSharingHasNoDirectTouch() {
        let vnc: any RemoteSession = VNCSession(connection: Connection())
        XCTAssertFalse(vnc.supportsDirectTouch)
        let moonlight: any RemoteSession = StreamSession(connection: Connection(), store: ConnectionStore())
        XCTAssertFalse(moonlight.supportsDirectTouch) // only known once a stream is running
    }

    // MARK: Quick actions

    @MainActor
    func testQuickActionsListRecentComputersFirst() {
        func computer(_ name: String, _ last: TimeInterval?) -> Connection {
            var c = Connection()
            c.name = name
            c.lastConnected = last.map { Date(timeIntervalSince1970: $0) }
            return c
        }
        let list = [computer("never-1", nil), computer("old", 100), computer("new", 300),
                    computer("never-2", nil), computer("mid", 200), computer("never-3", nil)]
        // Newest first, then the never-connected ones in list order, four at most.
        XCTAssertEqual(QuickActions.recent(list).map(\.name), ["new", "mid", "old", "never-1"])
        XCTAssertEqual(QuickActions.recent(Array(list.prefix(2))).map(\.name), ["old", "never-1"])
        XCTAssertTrue(QuickActions.recent([]).isEmpty)
    }

    // MARK: Protocol abstraction

    @MainActor
    func testBothBackendsAreRemoteSessions() {
        let connection = Connection()
        let moonlight: any RemoteSession = StreamSession(connection: connection, store: ConnectionStore())
        let vnc: any RemoteSession = VNCSession(connection: connection)
        XCTAssertEqual(moonlight.phase, .idle)
        XCTAssertEqual(vnc.phase, .idle)
        XCTAssertEqual(vnc.bitrateKbps, 0) // Screen Sharing has no adjustable bitrate
    }
}
