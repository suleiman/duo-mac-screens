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
