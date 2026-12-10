import XCTest
@testable import KroosKit

final class MockProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var seen: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var req = request
        if req.httpBody == nil, let s = req.httpBodyStream {
            s.open(); var d = Data(); var buf = [UInt8](repeating: 0, count: 4096)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; d.append(buf, count: n) }
            s.close(); req.httpBody = d
        }
        MockProtocol.seen.append(req)
        let (status, data) = MockProtocol.handler!(req)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class KroosKitTests: XCTestCase {
    private func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [MockProtocol.self]
        return URLSession(configuration: c)
    }
    private func jwt(exp: TimeInterval) -> String {
        let p = try! JSONSerialization.data(withJSONObject: ["exp": exp]).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJIUzI1NiJ9.\(p).sig"
    }

    func testTokenExpiry() {
        let exp = Date().timeIntervalSince1970 + 1800
        XCTAssertEqual(KroosToken.expiry(of: jwt(exp: exp))!.timeIntervalSince1970, exp, accuracy: 1)
        XCTAssertNil(KroosToken.expiry(of: "nope"))
    }

    func testSendsAppHeaderTokenAndKeepsConversation() async {
        MockProtocol.seen = []
        MockProtocol.handler = { _ in (200, #"{"answer":"Your plan is **Pro**.","conversationId":"conv_1","turnId":"turn_1","citations":[]}"#.data(using: .utf8)!) }
        let tok = jwt(exp: Date().timeIntervalSince1970 + 3000)
        let chat = KroosChat(publishableKey: "kroos_pk_test", appId: "ios:com.Example.App", session: session()) { tok }
        chat.screen = "Billing"
        let r = await chat.send("Which plan am I on?")
        XCTAssertEqual(r?.text, "Your plan is **Pro**.")
        _ = await chat.send("And when does it renew?")
        XCTAssertEqual(chat.messages.count, 4)
        let first = MockProtocol.seen[0]
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Kroos-App"), "ios:com.example.app")
        let b0 = try! JSONSerialization.jsonObject(with: first.httpBody!) as! [String: Any]
        XCTAssertEqual(b0["userToken"] as? String, tok)
        XCTAssertNil(b0["conversationId"])
        XCTAssertEqual((b0["context"] as? [String: Any])?["screen"] as? String, "Billing")
        let b1 = try! JSONSerialization.jsonObject(with: MockProtocol.seen[1].httpBody!) as! [String: Any]
        XCTAssertEqual(b1["conversationId"] as? String, "conv_1")
    }

    func testAnotherPersonStartsAFreshConversation() async {
        MockProtocol.seen = []
        MockProtocol.handler = { _ in (200, #"{"answer":"ok","conversationId":"conv_a","turnId":"t"}"#.data(using: .utf8)!) }
        final class Who: @unchecked Sendable { var sub: String? = "user-a" }
        let who = Who()
        let tok: @Sendable () async -> String? = {
            guard let s = who.sub else { return nil }
            let p = try! JSONSerialization.data(withJSONObject: ["sub": s, "exp": Date().timeIntervalSince1970 + 30]).base64EncodedString().replacingOccurrences(of: "=", with: "")
            return "eyJhbGciOiJIUzI1NiJ9.\(p).sig"
        }
        let chat = KroosChat(publishableKey: "kroos_pk_test", appId: "ios:a.b", session: session(), tokenProvider: tok)
        _ = await chat.send("my orders?")
        let first = await tok()
        XCTAssertEqual(KroosToken.subject(of: first), "user-a")
        who.sub = nil // signed out
        _ = await chat.send("hello")
        XCTAssertEqual(chat.messages.count, 2, "the signed-in person's messages are gone")
        let b1 = try! JSONSerialization.jsonObject(with: MockProtocol.seen[1].httpBody!) as! [String: Any]
        XCTAssertNil(b1["conversationId"], "a fresh conversation")
        XCTAssertNil(b1["userToken"])
    }

    func testRefreshesTokenOnceOn401() async {
        MockProtocol.seen = []
        var calls = 0
        MockProtocol.handler = { _ in
            calls += 1
            return calls == 1
                ? (401, #"{"error":{"code":"auth.enduser_token_invalid","message":"expired"}}"#.data(using: .utf8)!)
                : (200, #"{"answer":"ok","conversationId":"c","turnId":"t"}"#.data(using: .utf8)!)
        }
        let chat = KroosChat(publishableKey: "kroos_pk_test", appId: "ios:a.b", session: session()) { "eyJ.e30.x" }
        let r = await chat.send("hi")
        XCTAssertEqual(r?.text, "ok")
        XCTAssertEqual(MockProtocol.seen.count, 2)
    }

    func testErrorsSurface() async {
        MockProtocol.handler = { _ in (403, #"{"error":{"code":"auth.origin_not_allowed","message":"This app isn't allowed."}}"#.data(using: .utf8)!) }
        let chat = KroosChat(publishableKey: "kroos_pk_test", appId: "ios:a.b", session: session())
        let r = await chat.send("hi")
        XCTAssertNil(r)
        XCTAssertEqual(chat.lastError, "This app isn't allowed.")
    }

    func testCardsConfirmationsAndEmployeeFace() async {
        MockProtocol.seen = []
        MockProtocol.handler = { req in
            if req.url!.path.hasPrefix("/api/public/v1/actions/") { return (200, #"{"status":"done","summary":"Cancel booking B1","result":"Cancelled."}"#.data(using: .utf8)!) }
            return (200, #"{"answer":"Tap Confirm.","conversationId":"c1","conversationKey":"k1","turnId":"t1","face":"employee","dataCards":[{"title":"Booking B1","rows":[{"label":"When","value":"Dec 12"}]}],"confirmations":[{"id":"act_1","title":"Cancel booking B1","details":[{"label":"Booking","value":"B1"}],"expiresAt":"2030-01-01T00:00:00Z"}]}"#.data(using: .utf8)!)
        }
        let chat = KroosChat(publishableKey: "kroos_pk_test", appId: "ios:a.b", session: session()) { "eyJ.e30.x" }
        let r = await chat.send("cancel my booking")!
        XCTAssertEqual(r.face, "employee")
        XCTAssertEqual(r.cards.first?.rows.first?.value, "Dec 12")
        XCTAssertEqual(r.confirmations.first?.id, "act_1")
        _ = await chat.send("thanks")
        let b1 = try! JSONSerialization.jsonObject(with: MockProtocol.seen[1].httpBody!) as! [String: Any]
        XCTAssertEqual(b1["conversationKey"] as? String, "k1")
        let done = await chat.decide(r.confirmations[0], confirm: true)
        XCTAssertTrue(done!.text.hasPrefix("Done: Cancel booking B1."))
        let act = MockProtocol.seen.last!
        XCTAssertEqual(act.url!.path, "/api/public/v1/actions/act_1")
        XCTAssertEqual((try! JSONSerialization.jsonObject(with: act.httpBody!) as! [String: Any])["confirm"] as? Bool, true)
        XCTAssertTrue(chat.messages.allSatisfy { $0.confirmations.isEmpty }, "the card goes once decided")
    }

    func testInboxNoticesOnlyWhenSignedIn() async {
        MockProtocol.seen = []
        MockProtocol.handler = { _ in (200, #"{"messages":[{"id":"msg_1","text":"Your booking was approved.","url":"https://biz.example/b/1","label":"View"}]}"#.data(using: .utf8)!) }
        let anon = KroosChat(publishableKey: "kroos_pk_test", appId: "ios:a.b", session: session())
        let none = await anon.checkInbox()
        XCTAssertEqual(none, 0)
        XCTAssertTrue(MockProtocol.seen.isEmpty, "no request without a signed-in person")
        let chat = KroosChat(publishableKey: "kroos_pk_test", appId: "ios:a.b", session: session()) { "eyJ.e30.x" }
        let got = await chat.checkInbox()
        XCTAssertEqual(got, 1)
        XCTAssertTrue(chat.messages[0].isNotice)
        XCTAssertEqual(chat.messages[0].link?.absoluteString, "https://biz.example/b/1")
        await chat.setNotices(false)
        XCTAssertEqual(MockProtocol.seen.last!.url!.path, "/api/public/v1/notices")
    }
}
