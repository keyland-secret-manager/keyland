import XCTest
@testable import KeylandCore

final class UpdateTests: XCTestCase {
    func testExpectedSHA256Parsing() {
        let sums = "abc123  Keyland-0.3.2.app.zip\ndef456  SHA256SUMS\n"
        XCTAssertEqual(Update.expectedSHA256(in: sums, for: "Keyland-0.3.2.app.zip"), "abc123")
        XCTAssertEqual(Update.expectedSHA256(in: sums, for: "SHA256SUMS"), "def456")
        XCTAssertNil(Update.expectedSHA256(in: sums, for: "别的.zip"))
    }

    /// 换包：新的就位、旧的挪去 `.old-*` 还能读回来（回滚要用它）。
    func testSwapAppPutsNewInPlace() throws {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kl-swap-\(UUID().uuidString)")
        let target = dir.appendingPathComponent("Keyland.app")
        let extracted = dir.appendingPathComponent("new").appendingPathComponent("Keyland.app")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        try "旧".write(to: target.appendingPathComponent("v"), atomically: true, encoding: .utf8)
        try "新".write(to: extracted.appendingPathComponent("v"), atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: dir) }

        let old = try Update.swapApp(from: extracted, to: target.path, reopen: false) { _ in }
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("v"), encoding: .utf8), "新")
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: old).appendingPathComponent("v"), encoding: .utf8), "旧")
    }

    /// 目标不在就报错，不静默装到别处。
    func testSwapAppFailsWhenTargetMissing() {
        XCTAssertThrowsError(
            try Update.swapApp(from: URL(fileURLWithPath: "/nope"), to: "/no/such.app", reopen: false) { _ in }
        )
    }
}
