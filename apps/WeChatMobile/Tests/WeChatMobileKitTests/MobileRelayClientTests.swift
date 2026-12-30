import XCTest
@testable import WeChatMobileKit

final class MobileRelayClientTests: XCTestCase {
    func testTLSFingerprintValidation() {
        let valid64 = String(repeating: "ab", count: 32)
        let colonSeparated = stride(from: 0, to: 64, by: 2)
            .map { idx -> String in
                let start = valid64.index(valid64.startIndex, offsetBy: idx)
                let end = valid64.index(start, offsetBy: 2)
                return String(valid64[start..<end])
            }
            .joined(separator: ":")

        XCTAssertTrue(MobileRelayTLSDelegate.isValidFingerprint(""))
        XCTAssertTrue(MobileRelayTLSDelegate.isValidFingerprint("   "))
        XCTAssertTrue(MobileRelayTLSDelegate.isValidFingerprint(valid64))
        XCTAssertTrue(MobileRelayTLSDelegate.isValidFingerprint(valid64.uppercased()))
        XCTAssertTrue(MobileRelayTLSDelegate.isValidFingerprint(colonSeparated))
        XCTAssertTrue(MobileRelayTLSDelegate.isValidFingerprint("sha256:\(colonSeparated)"))

        // Malformed / truncated / non-hex fingerprints must be rejected (fail-closed)
        XCTAssertFalse(MobileRelayTLSDelegate.isValidFingerprint("not-a-hex-pin"))
        XCTAssertFalse(MobileRelayTLSDelegate.isValidFingerprint(String(repeating: "a", count: 63)))
        XCTAssertFalse(MobileRelayTLSDelegate.isValidFingerprint(String(repeating: "a", count: 65)))
        XCTAssertFalse(MobileRelayTLSDelegate.isValidFingerprint(String(repeating: "z", count: 64)))
    }

    @MainActor
    func testParsePairingURI() {
        let uri = "wechatrelay://connect?url=https://relay.example.com:8765&token=secret123&fp=AA:BB&name=Home%20Mac&service=WeChat"
        let parsed = RelayAccountManager.parsePairingURI(uri)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.url, "https://relay.example.com:8765")
        XCTAssertEqual(parsed?.token, "secret123")
        XCTAssertEqual(parsed?.fp, "AA:BB")
        XCTAssertEqual(parsed?.name, "Home Mac")
        XCTAssertEqual(parsed?.service, "WeChat")

        XCTAssertNil(RelayAccountManager.parsePairingURI("https://example.com"))
        XCTAssertNil(RelayAccountManager.parsePairingURI("wechatrelay://connect?token=only"))
        XCTAssertNil(RelayAccountManager.parsePairingURI("wechatrelay://connect?url="))
    }
}
