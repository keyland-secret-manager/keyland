import XCTest
@testable import KeylandCore

/// token 形状表（`Tokens.swift`）钉的是"存进去的东西以后还能不能用"：
/// 本地造的必须过自己的校验；provider 那些绝不许本地造；粘贴截断要当场报；
/// 提示字段不许把整条凭据摊在 `ls`、菜单和备份的明文头里。
final class TokensTests: XCTestCase {

    // 照各家格式手拼的假值，不是真凭据
    private let pat = "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"                     // ghp_ + 36
    private let fine = "github_pat_" + String(repeating: "A", count: 22) + "_"
        + String(repeating: "b", count: 59)
    private let awsID = "AKIAABCDEFGHIJKLMNOP"                                            // AKIA + 16
    private let awsSecret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"                   // 40 位含 /
    private let stripe = "sk_live_" + String(repeating: "A1b2C3d4E5f6G7h8I9j0K1L2", count: 1)

    // MARK: - 本地能造的

    func testLocalFormatsGenerateValuesThatPassTheirOwnCheck() throws {
        let local = Tokens.all.filter { $0.issuer.isLocal }
        XCTAssertEqual(local.count, 4, "表里多了/少了本地种类，下面的长度钉子要一起改")
        for f in local {
            let make = try XCTUnwrap(f.make, "\(f.id) 标成本地可生成却没给生成器")
            let made = make()
            XCTAssertNil(f.check(made), "\(f.id) 自己造的值过不了自己的校验：\(f.check(made) ?? "")")
            let again = make()
            XCTAssertEqual(again.count, made.count, "\(f.id) 长度不稳定")
            XCTAssertNotEqual(again, made, "\(f.id) 两次生成一模一样，随机源有问题")
            switch f.id {
            case "hex32": XCTAssertEqual(made.count, 64, "32 字节该是 64 位 hex")
            case "github-webhook": XCTAssertEqual(made.count, 40, "SHA-1 摘要长度该是 40 位 hex")
            case "base64url32":
                XCTAssertEqual(made.count, 43, "32 字节的 base64url 去填充该是 43 位")
                XCTAssertFalse(made.contains("+") || made.contains("/") || made.contains("="),
                               "要能直接放进 URL，不能带 base64 的 +/= ：\(made)")
            case "base62-40":
                XCTAssertEqual(made.count, 40)
                XCTAssertTrue(made.allSatisfy { $0.isLetter || $0.isNumber },
                              "base62 里不该有符号：\(made)")
            default: XCTFail("没钉长度的本地种类：\(f.id)")
            }
        }
    }

    func testGenerateRefusesProviderFormats() {
        let provider = Tokens.all.filter { !$0.issuer.isLocal }
        XCTAssertEqual(provider.count, 6, "表里多了/少了 provider 种类")
        for f in provider {
            XCTAssertNil(f.make, "\(f.id) 是 provider 签发的，不该带生成器")
            XCTAssertThrowsError(try Tokens.generate(as: f.id), "\(f.id) 居然能在本地造出来") { error in
                guard case RotationError.providerIssued(let kind) = error else {
                    return XCTFail("\(f.id) 抛的不是 RotationError：\(error)")
                }
                XCTAssertEqual(kind.id, f.id)
                // 话里得说清"谁能签发"，用户才知道去哪儿要新的
                XCTAssertTrue(error.localizedDescription.contains("只有"),
                              error.localizedDescription)
            }
        }
    }

    func testGenerateRejectsUnknownFormat() {
        XCTAssertThrowsError(try Tokens.generate(as: "totally-made-up"))
    }

    // MARK: - 校验：形状对得上的那些

    func testProviderShapesAcceptWellFormedValues() {
        XCTAssertNil(Tokens.githubPAT.check(pat), Tokens.githubPAT.check(pat) ?? "")
        XCTAssertNil(Tokens.githubFine.check(fine), Tokens.githubFine.check(fine) ?? "")
        XCTAssertNil(Tokens.awsKeyID.check(awsID), Tokens.awsKeyID.check(awsID) ?? "")
        XCTAssertNil(Tokens.awsSecret.check(awsSecret), Tokens.awsSecret.check(awsSecret) ?? "")
        XCTAssertNil(Tokens.stripeKey.check(stripe), Tokens.stripeKey.check(stripe) ?? "")
    }

    func testTruncatedPasteSaysSo() {
        // 少一两位是最常见的事故：话里必须点明"截断"，否则用户会以为格式选错了
        let cut = String(pat.dropLast())
        let why = try! XCTUnwrap(Tokens.githubPAT.check(cut))
        XCTAssertTrue(why.contains("36"), why)
        XCTAssertTrue(why.contains("截断"), why)

        let shortStripe = try! XCTUnwrap(Tokens.stripeKey.check("sk_test_" + String(repeating: "a", count: 12)))
        XCTAssertTrue(shortStripe.contains("至少 24 位"), shortStripe)

        let cutFine = try! XCTUnwrap(Tokens.githubFine.check(String(fine.dropLast(7))))
        XCTAssertTrue(cutFine.contains("59"), cutFine)
    }

    func testLookalikeFormatsAreToldApart() {
        // 长错的样式多半是另一种，提示里就该写该用哪个 --format
        let fineAsClassic = try! XCTUnwrap(Tokens.githubPAT.check(fine))
        XCTAssertTrue(fineAsClassic.contains("github-fine"), fineAsClassic)

        let asia = try! XCTUnwrap(Tokens.awsKeyID.check("ASIA" + String(awsID.dropFirst(4))))
        XCTAssertTrue(asia.contains("STS"), asia)

        let lower = try! XCTUnwrap(Tokens.awsKeyID.check("AKIA" + String(repeating: "a", count: 16)))
        XCTAssertTrue(lower.contains("A-Z 与 2-7"), lower)

        let notJWT = try! XCTUnwrap(Tokens.jwt.check("hello.world"))
        XCTAssertTrue(notJWT.contains("三段"), notJWT)
    }

    // MARK: - JWT

    private func b64url(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func testJWTShapeChecks() {
        let header = b64url(#"{"alg":"HS256","typ":"JWT"}"#)
        let payload = b64url(#"{"sub":"1234567890"}"#)
        XCTAssertNil(Tokens.jwt.check("\(header).\(payload).dGVzdA"), Tokens.jwt.check("\(header).\(payload).dGVzdA") ?? "")

        let twoParts = Tokens.jwt.check("\(header).\(payload)")
        XCTAssertTrue(twoParts!.contains("三段"), twoParts!)

        let noAlg = b64url(#"{"typ":"JWT"}"#)
        let missingAlg = Tokens.jwt.check("\(noAlg).\(payload).dGVzdA")
        XCTAssertTrue(missingAlg!.contains("alg"), missingAlg!)

        let notJSON = Tokens.jwt.check("\(b64url("hello world")).\(payload).dGVzdA")
        XCTAssertTrue(notJSON!.contains("JSON"), notJSON!)

        let unsigned = Tokens.jwt.check("\(header).\(payload).")
        XCTAssertTrue(unsigned!.contains("没签名"), unsigned!)

        let badChars = Tokens.jwt.check("\(header).\(payload).sig+na")
        XCTAssertTrue(badChars!.contains("base64url"), badChars!)
    }

    // MARK: - 认种类

    func testInferPicksTheNarrowestMatch() {
        XCTAssertEqual(Tokens.infer(pat)?.id, "github-pat")
        XCTAssertEqual(Tokens.infer(fine)?.id, "github-fine")
        XCTAssertEqual(Tokens.infer(awsID)?.id, "aws-key-id")
        XCTAssertEqual(Tokens.infer(awsSecret)?.id, "aws-secret")
        XCTAssertEqual(Tokens.infer(stripe)?.id, "stripe-key")
        // 40 位 hex 同时也是合法 base62：表里 github-webhook 排在 base62-40 前面才认得对
        XCTAssertEqual(Tokens.infer(String(repeating: "a", count: 40))?.id, "github-webhook")
        XCTAssertEqual(Tokens.infer(String(repeating: "0123456789abcdef", count: 4))?.id, "hex32")
        XCTAssertEqual(Tokens.infer("Zz9" + String(repeating: "Q", count: 37))?.id, "base62-40")
        XCTAssertEqual(Tokens.infer(Tokens.base64url32.make!())?.id, "base64url32")
        XCTAssertNil(Tokens.infer("短"), "认不出就该 nil，让调用方去问用户")
    }

    // MARK: - 提示字段

    func testHintNeverLeaksTheWholeValue() {
        let hint = Tokens.githubPAT.hint(pat)
        XCTAssertEqual(hint, "ghp_ABCD…6789")
        XCTAssertFalse(pat.contains(hint), "hint 不该是原串的子串那么长：\(hint)")
        XCTAssertFalse(hint.contains("GHIJKLMNOP"), "中间那截不该出现在提示字段里：\(hint)")

        // 短值也不能整条摊开：`ls`、菜单栏、备份的明文头里都是这个字段
        XCTAssertEqual(Tokens.base62_40.hint("abc123"), "abc1…")
        let longHint = Tokens.base62_40.hint(String(repeating: "k", count: 40))
        XCTAssertEqual(longHint, "kkkkkkkk…kkkk")
    }
}
