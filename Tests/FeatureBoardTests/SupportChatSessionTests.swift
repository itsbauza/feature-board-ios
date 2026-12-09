import XCTest
@testable import FeatureBoard

/// A chat server in memory: answers the visitor API the way Feedbapp does.
private final class StubServer: URLProtocol {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var handler: (URLRequest) -> (Int, String) = { _ in (404, "{}") }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var request = request
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
            stream.close()
            request.httpBody = data
        }
        Self.requests.append(request)
        let (status, body) = Self.handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class MemoryStore: SupportChatTokenStore {
    var tokens: [String: String] = [:]
    func token(for inbox: String) -> String? { tokens[inbox] }
    func setToken(_ token: String?, for inbox: String) { tokens[inbox] = token }
}

private func message(_ seq: Int, _ sender: String, _ body: String) -> String {
    #"{"id":"m\#(seq)","seq":\#(seq),"sender":"\#(sender)","authorName":null,"body":"\#(body)","source":null,"createdAt":"2026-12-09T10:0\#(seq):00.000Z"}"#
}

@MainActor
final class SupportChatSessionTests: XCTestCase {
    private var store = MemoryStore()

    override func setUp() {
        StubServer.requests = []
        store = MemoryStore()
    }

    private func session(tokenProvider: (@MainActor () async throws -> String)? = nil, notifications: Bool = false) -> SupportChatSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        let chat = SupportChat(url: URL(string: "https://chat.example/chat/fodmi")!, tokenProvider: tokenProvider,
                               onNotificationsAllowed: notifications ? {} : nil)
        return SupportChatSession(chat: chat, source: "paywall-gate", session: URLSession(configuration: configuration), store: store,
                                  pollInterval: .milliseconds(20), notificationStatus: .notDetermined)
    }

    func testTheAPILivesBesideTheChatLink() {
        let chat = SupportChat(url: URL(string: "https://feedbapp.example/chat/fodmi")!)
        XCTAssertEqual(SupportChatSession.apiBase(chat)?.absoluteString, "https://feedbapp.example/api/v1/chats/fodmi")
    }

    func testAnAnonymousFirstMessageCreatesAVisitorAndKeepsItsToken() async {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/chats/fodmi/config"): (200, #"{"id":"fodmi","name":"Fodmi Support","accentColor":"blue","greeting":"Hi!"}"#)
            case ("POST", "/api/v1/chats/fodmi/visitors"): (201, #"{"token":"rf_cv_new","visitor":{}}"#)
            case ("POST", "/api/v1/chats/fodmi/messages"): (201, #"{"conversationId":"c1","message":\#(message(1, "visitor", "Hello"))}"#)
            default: (404, "{}")
            }
        }
        let chat = session()
        await chat.reload()
        XCTAssertEqual(chat.phase, .ready)
        XCTAssertEqual(chat.name, "Fodmi Support")
        XCTAssertTrue(chat.messages.isEmpty)
        // No token yet: nothing to read before the first message.
        XCTAssertFalse(StubServer.requests.contains { $0.url!.path.hasSuffix("/me") })

        let sent = await chat.send("  Hello  ")
        XCTAssertTrue(sent)
        XCTAssertEqual(chat.messages.map(\.body), ["Hello"])
        XCTAssertEqual(chat.messages.first?.delivery, .sent)
        XCTAssertEqual(store.tokens["fodmi"], "rf_cv_new")
        let post = StubServer.requests.last!
        XCTAssertEqual(post.value(forHTTPHeaderField: "Authorization"), "Bearer rf_cv_new")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: post.httpBody!) as? [String: String], ["body": "Hello", "source": "paywall-gate"])
    }

    func testASignedInPersonReadsTheirConversationAndGetsReplies() async {
        var replied = false
        StubServer.handler = { request in
            XCTAssertNotEqual(request.url!.path, "/api/v1/chats/fodmi/visitors")
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": return (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case "/api/v1/chats/fodmi/me":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer rf_cv_account")
                if let query = request.url!.query, query.hasPrefix("after=") {
                    // The team answers once, then closes the conversation.
                    let reply = query == "after=1" && !replied ? message(2, "team", "Hi there") : ""
                    if !reply.isEmpty { replied = true }
                    return (200, #"{"visitor":{},"conversation":{"id":"c1","status":"closed"},"messages":[\#(reply)]}"#)
                }
                return (200, #"{"visitor":{},"conversation":{"id":"c1","status":"open"},"messages":[\#(message(1, "visitor", "Help"))]}"#)
            default: return (404, "{}")
            }
        }
        let chat = session(tokenProvider: { "rf_cv_account" })
        let running = Task { await chat.run() }
        try? await Task.sleep(for: .milliseconds(300))
        running.cancel()
        _ = await running.value
        XCTAssertEqual(chat.messages.map(\.body), ["Help", "Hi there"])
        XCTAssertEqual(chat.messages.last?.sender, .team)
        XCTAssertTrue(chat.isClosed)
        XCTAssertNil(store.tokens["fodmi"], "A signed-in person's token isn't kept on the device")
        XCTAssertEqual(SupportChat.visibleChats, 0)
    }

    func testAFailedMessageStaysForARetry() async {
        var fail = true
        StubServer.handler = { request in
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case "/api/v1/chats/fodmi/me": (200, #"{"visitor":{},"conversation":null,"messages":[]}"#)
            case "/api/v1/chats/fodmi/messages": fail ? (429, #"{"message":"slow down"}"#) : (201, #"{"conversationId":"c1","message":\#(message(1, "visitor", "Hey"))}"#)
            default: (404, "{}")
            }
        }
        store.tokens["fodmi"] = "rf_cv_kept"
        let chat = session()
        await chat.reload()
        let first = await chat.send("Hey")
        XCTAssertFalse(first)
        XCTAssertEqual(chat.problem, .tooFast)
        XCTAssertEqual(chat.messages.first?.delivery, .failed)
        fail = false
        let again = await chat.retry(chat.messages[0])
        XCTAssertTrue(again)
        XCTAssertNil(chat.problem)
        XCTAssertEqual(chat.messages.map(\.delivery), [.sent])
    }

    func testAnExpiredAnonymousTokenStartsOver() async {
        StubServer.handler = { request in
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case "/api/v1/chats/fodmi/me": (401, #"{"message":"Start a new chat to continue."}"#)
            default: (404, "{}")
            }
        }
        store.tokens["fodmi"] = "rf_cv_old"
        let chat = session()
        await chat.reload()
        XCTAssertEqual(chat.phase, .ready)
        XCTAssertNil(store.tokens["fodmi"])
    }

    func testTheNotificationOfferFollowsTheFirstMessage() async {
        UserDefaults.standard.removeObject(forKey: "featureboard-chat:fodmi:notify")
        StubServer.handler = { request in
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case "/api/v1/chats/fodmi/me": (200, #"{"visitor":{},"conversation":null,"messages":[]}"#)
            case "/api/v1/chats/fodmi/messages": (201, #"{"conversationId":"c1","message":\#(message(1, "visitor", "Hey"))}"#)
            default: (404, "{}")
            }
        }
        store.tokens["fodmi"] = "rf_cv_kept"
        let chat = session(notifications: true)
        await chat.reload()
        XCTAssertFalse(chat.offersNotifications)
        await chat.send("Hey")
        XCTAssertTrue(chat.offersNotifications)
        chat.declineNotifications()
        XCTAssertFalse(chat.offersNotifications)
        UserDefaults.standard.removeObject(forKey: "featureboard-chat:fodmi:notify")
    }

    func testTheChatFailsToOpenWithoutAConnection() async {
        StubServer.handler = { _ in (503, "{}") }
        let chat = session()
        await chat.reload()
        XCTAssertEqual(chat.phase, .failed)
    }
}
