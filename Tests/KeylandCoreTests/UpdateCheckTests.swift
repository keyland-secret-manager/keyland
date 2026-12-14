import XCTest
@testable import KeylandCore

/// 更新监测（UpdateCheck.swift）：版本比较与"挑哪一版"的规矩。
/// 网络那层不进测试（测网络不是测规矩）；`latest(in:)` 吃的是 GitHub 的真实响应形状。
final class UpdateCheckTests: XCTestCase {
    private func release(_ tag: String, prerelease: Bool = false, draft: Bool = false,
                         url: String? = nil) -> JSONValue {
        .object([
            "tag_name": .string(tag),
            "html_url": .string(url ?? "https://github.com/keyland-secret-manager/keyland/releases/tag/\(tag)"),
            "prerelease": .bool(prerelease),
            "draft": .bool(draft),
        ])
    }

    func testSemverOrdering() {
        XCTAssertLessThan(Semver("0.2.0-beta.1")!, Semver("0.2.0")!, "prerelease 排在正式版前")
        XCTAssertLessThan(Semver("0.2.0-beta.1")!, Semver("0.2.0-beta.2")!)
        XCTAssertLessThan(Semver("0.1.9")!, Semver("0.2.0")!)
        XCTAssertLessThan(Semver("v0.2.0")!, Semver("0.3.0")!, "带不带 v 都认")
        XCTAssertEqual(Semver("v0.2.0-beta.1")!.description, "0.2.0-beta.1")
        XCTAssertNil(Semver("不是版本号"))
        XCTAssertNil(Semver("0.2"))
    }

    func testLatestPicksNewestIncludingPrereleaseForBetaUser() {
        let releases: JSONValue = .array([
            release("0.2.0-beta.2", prerelease: true),
            release("0.2.0-beta.1", prerelease: true),
            release("0.1.0"),
        ])
        let got = UpdateCheck.latest(in: releases, current: Semver("0.2.0-beta.1")!)
        XCTAssertEqual(got?.tag, "0.2.0-beta.2", "beta 用户追 beta")
    }

    func testStableUserIsNotPushedToPrerelease() {
        let releases: JSONValue = .array([
            release("0.3.0-beta.1", prerelease: true),
            release("0.2.5"),
            release("0.1.0"),
        ])
        let got = UpdateCheck.latest(in: releases, current: Semver("0.2.0")!)
        XCTAssertEqual(got?.tag, "0.2.5", "稳定版用户只看稳定版，别拿 beta 催他")
    }

    func testDraftsAndJunkAreSkipped() {
        let releases: JSONValue = .array([
            release("9.9.9", draft: true),            // draft 不算
            .object(["tag_name": .string("乱七八糟")]),  // 认不出版本号的条目跳过
            release("0.2.1"),
        ])
        let got = UpdateCheck.latest(in: releases, current: Semver("0.2.0")!)
        XCTAssertEqual(got?.tag, "0.2.1")
        XCTAssertEqual(got?.url.contains("0.2.1"), true)
    }

    func testUpToDateComparesEqualOrNewer() {
        let releases: JSONValue = .array([release("0.2.0-beta.1")])
        let r = UpdateCheck.latest(in: releases, current: Semver("0.2.0-beta.1")!)
        XCTAssertNotNil(r)
        XCTAssertFalse(r!.version > Semver("0.2.0-beta.1")!, "自己这版不算新版")
    }
}

/// 两个开关（Settings.swift）：缺省开、写了才变、describe 不装作用户选过。
final class SettingsTests: XCTestCase {
    private let kek = Data((0..<32).map { UInt8($0 &+ 3) })

    private func makeVault() throws -> Vault {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-settings-test-\(UUID().uuidString)")
        return try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kek))
    }

    func testDefaultsAreOnAndDescribeSaysSo() throws {
        let v = try makeVault()
        XCTAssertTrue(Settings.isOn(v, Settings.menuBarKey))
        XCTAssertTrue(Settings.isOn(v, Settings.cloudKey))
        XCTAssertEqual(Settings.describe(v, Settings.cloudKey), "开（默认）")
    }

    func testSetOffThenOn() throws {
        let v = try makeVault()
        try Settings.set(v, Settings.cloudKey, on: false)
        XCTAssertFalse(Settings.isOn(v, Settings.cloudKey))
        XCTAssertEqual(Settings.describe(v, Settings.cloudKey), "关（你设的）")
        try Settings.set(v, Settings.cloudKey, on: true)
        XCTAssertTrue(Settings.isOn(v, Settings.cloudKey))
        XCTAssertEqual(Settings.describe(v, Settings.cloudKey), "开（你设的）")
    }
}
