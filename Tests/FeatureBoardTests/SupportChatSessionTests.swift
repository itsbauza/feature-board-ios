import UserNotifications
import XCTest
@testable import FeatureBoard

/// A chat server in memory: answers the visitor API the way Feedbapp does.
final class StubServer: URLProtocol {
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

final class MemoryStore: SupportChatTokenStore {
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

    private func session(tokenProvider: (@MainActor () async throws -> String)? = nil, notifications: Bool = false,
                         status: UNAuthorizationStatus = .notDetermined) -> SupportChatSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        let chat = SupportChat(url: URL(string: "https://chat.example/chat/fodmi")!, tokenProvider: tokenProvider,
                               onNotificationsAllowed: notifications ? {} : nil)
        return SupportChatSession(chat: chat, source: "paywall-gate", session: URLSession(configuration: configuration), store: store,
                                  pollInterval: .milliseconds(20), notificationStatus: { status })
    }

    func testTheTeamPhotosComeFromTheChatServer() async {
        StubServer.handler = { request in
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi","photoUrls":["/api/v1/chats/fodmi/photos/1a2b3c4d5e6f7a8b","/api/v1/chats/fodmi/photos/0011223344556677"]}"#)
            case "/api/v1/chats/fodmi/me": (200, #"{"visitor":{},"conversation":null,"messages":[]}"#)
            default: (404, "{}")
            }
        }
        let chat = session(tokenProvider: { "rf_cv_account" })
        await chat.reload()
        XCTAssertEqual(chat.photoURLs.map(\.absoluteString), ["https://chat.example/api/v1/chats/fodmi/photos/1a2b3c4d5e6f7a8b", "https://chat.example/api/v1/chats/fodmi/photos/0011223344556677"])
    }

    func testAnAnonymousPersonIsAskedForAnEmailAfterWriting() async {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/chats/fodmi/config"): (200, ##"{"id":"fodmi","name":"Fodmi","accentColor":"#2f9e6b","greeting":"Hi"}"##)
            case ("POST", "/api/v1/chats/fodmi/visitors"): (201, #"{"token":"rf_cv_new","visitor":{}}"#)
            case ("POST", "/api/v1/chats/fodmi/messages"): (201, #"{"conversationId":"c1","message":\#(message(1, "visitor", "Hello"))}"#)
            case ("PATCH", "/api/v1/chats/fodmi/me"):
                String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("not-an-email") ? (400, "{}") : (200, #"{"email":"ana@example.com","verified":false}"#)
            default: (404, "{}")
            }
        }
        UserDefaults.standard.removeObject(forKey: "featureboard-chat:fodmi:email")
        let chat = session()
        await chat.reload()
        XCTAssertFalse(chat.asksForEmail, "Not before the first message")
        await chat.send("Hello")
        XCTAssertTrue(chat.asksForEmail)
        let rejected = await chat.saveEmail("not-an-email")
        XCTAssertFalse(rejected)
        XCTAssertEqual(chat.problem, .rejected)
        let saved = await chat.saveEmail(" ana@example.com ")
        XCTAssertTrue(saved)
        XCTAssertEqual(chat.savedEmail, "ana@example.com")
        XCTAssertFalse(chat.asksForEmail)
        XCTAssertTrue(String(decoding: StubServer.requests.last!.httpBody!, as: UTF8.self).contains(#""email":"ana@example.com""#))
    }

    func testNoEmailQuestionForAppsWithNotificationsOrPeopleWhoDeclined() async {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/chats/fodmi/config"): (200, ##"{"id":"fodmi","name":"Fodmi","accentColor":"#2f9e6b","greeting":"Hi"}"##)
            case ("POST", "/api/v1/chats/fodmi/visitors"): (201, #"{"token":"rf_cv_new","visitor":{}}"#)
            case ("POST", "/api/v1/chats/fodmi/messages"): (201, #"{"conversationId":"c1","message":\#(message(1, "visitor", "Hello"))}"#)
            default: (404, "{}")
            }
        }
        UserDefaults.standard.removeObject(forKey: "featureboard-chat:fodmi:email")
        let notifying = session(notifications: true)
        await notifying.reload()
        await notifying.send("Hello")
        XCTAssertFalse(notifying.asksForEmail)

        store = MemoryStore()
        let declining = session()
        await declining.reload()
        await declining.send("Hello")
        XCTAssertTrue(declining.asksForEmail)
        declining.declineEmail()
        XCTAssertFalse(declining.asksForEmail)
        UserDefaults.standard.removeObject(forKey: "featureboard-chat:fodmi:email")
    }

    func testAConversationStartedInTheWebChatCarriesOn() async {
        store.tokens[SupportChatUnread.webKey("fodmi")] = "rf_cv_web"
        StubServer.handler = { request in
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": (200, ##"{"id":"fodmi","name":"Fodmi","accentColor":"#2f9e6b","greeting":"Hi"}"##)
            case "/api/v1/chats/fodmi/me" where request.value(forHTTPHeaderField: "Authorization") == "Bearer rf_cv_web":
                (200, #"{"visitor":{"email":"ana@example.com","verified":false},"conversation":{"id":"c1","status":"open"},"messages":[\#(message(1, "visitor", "From the web"))]}"#)
            default: (404, "{}")
            }
        }
        let chat = session()
        await chat.reload()
        XCTAssertEqual(chat.messages.map(\.body), ["From the web"])
        XCTAssertEqual(store.tokens["fodmi"], "rf_cv_web")
        XCTAssertFalse(chat.asksForEmail, "The team already has their email")
        XCTAssertNotNil(chat.accentColor)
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
        let post = StubServer.requests.last { $0.url!.path.hasSuffix("/messages") }!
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

    func testBothSidesLearnWhatWasRead() async {
        var teamRead = 0
        StubServer.handler = { request in
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": return (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case "/api/v1/chats/fodmi/me":
                let messages = request.url!.query == nil ? "\(message(1, "visitor", "Help")),\(message(2, "team", "Sure")),\(message(3, "visitor", "Thanks"))" : ""
                return (200, #"{"visitor":{},"conversation":{"id":"c1","status":"open","receipts":{"visitor":{"readSeq":0},"team":{"readSeq":\#(teamRead),"readAt":null}}},"messages":[\#(messages)]}"#)
            case "/api/v1/chats/fodmi/me/read": return (200, "{}")
            default: return (404, "{}")
            }
        }
        store.tokens["fodmi"] = "rf_cv_kept"
        let chat = session()
        teamRead = 1
        await chat.reload()
        XCTAssertEqual(chat.messages.map(\.isRead), [true, false, false], "Only the person's own messages, up to where the team has read")
        XCTAssertFalse(StubServer.requests.contains { $0.url!.path.hasSuffix("/read") }, "Nothing is on screen until run()")
        let running = Task { await chat.run() }
        teamRead = 3
        try? await Task.sleep(for: .milliseconds(300))
        running.cancel()
        _ = await running.value
        XCTAssertEqual(chat.messages.map(\.isRead), [true, false, true])
        let reads = StubServer.requests.filter { $0.url!.path.hasSuffix("/me/read") }
        XCTAssertEqual(reads.count, 1, "Each step is told once")
        XCTAssertEqual(try reads.first.map { try JSONSerialization.jsonObject(with: $0.httpBody!) as? [String: Int] }, ["seq": 2])
    }

    func testAnAnswerThatCameInJustBeforeAMessageIsntSkipped() async {
        StubServer.handler = { request in
            switch request.url!.path {
            case "/api/v1/chats/fodmi/config": return (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case "/api/v1/chats/fodmi/messages": return (201, #"{"conversationId":"c1","message":\#(message(3, "visitor", "Hello?"))}"#)
            case "/api/v1/chats/fodmi/me":
                let after = Int(request.url!.query?.split(separator: "=").last ?? "0")!
                // The team's answer (2) is there from the start of polling, but the person writes (3) before seeing it.
                let messages = after == 0 && request.url!.query == nil ? [message(1, "visitor", "Help")]
                    : [(2, message(2, "team", "Here")), (3, message(3, "visitor", "Hello?"))].filter { $0.0 > after }.map(\.1)
                return (200, #"{"visitor":{},"conversation":{"id":"c1","status":"open"},"messages":[\#(messages.joined(separator: ","))]}"#)
            default: return (404, "{}")
            }
        }
        store.tokens["fodmi"] = "rf_cv_kept"
        let chat = session()
        await chat.reload()
        await chat.send("Hello?")
        XCTAssertEqual(chat.messages.map(\.body), ["Help", "Hello?"])
        await chat.poll()
        XCTAssertEqual(chat.messages.map(\.body), ["Help", "Here", "Hello?"])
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

    func testTheTeamLearnsWhetherNotificationsAreOnOncePerOpening() async {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/chats/fodmi/config"): (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case ("GET", "/api/v1/chats/fodmi/me"): (200, #"{"visitor":{},"conversation":null,"messages":[]}"#)
            case ("POST", "/api/v1/chats/fodmi/messages"): (201, #"{"conversationId":"c1","message":\#(message(1, "visitor", "Hey"))}"#)
            // A server that doesn't know the field yet: the chat goes on.
            default: (400, "{}")
            }
        }
        store.tokens["fodmi"] = "rf_cv_kept"
        let chat = session(status: .denied)
        await chat.reload()
        XCTAssertEqual(chat.phase, .ready)
        let sent = await chat.send("Hey")
        XCTAssertTrue(sent)
        await chat.reload()
        let reports = StubServer.requests.filter { $0.httpMethod == "PATCH" }
        XCTAssertEqual(reports.map(\.url!.path), ["/api/v1/chats/fodmi/me"])
        XCTAssertEqual(reports.first?.value(forHTTPHeaderField: "Authorization"), "Bearer rf_cv_kept")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: reports[0].httpBody!) as? [String: String], ["notifications": "off"])
    }

    func testEveryPermissionHasAWordForTheTeam() {
        XCTAssertEqual([UNAuthorizationStatus.authorized, .provisional, .ephemeral, .denied, .notDetermined].map(\.reported),
                       ["on", "on", "on", "off", "not_asked"])
    }

    func testTheChatFailsToOpenWithoutAConnection() async {
        StubServer.handler = { _ in (503, "{}") }
        let chat = session()
        await chat.reload()
        XCTAssertEqual(chat.phase, .failed)
    }

    func testCardsArriveAndATapIsRecordedOnce() async {
        let offer = #"{"id":"m2","seq":2,"sender":"team","authorName":"Ana","body":"Here you go","source":null,"card":{"type":"offer","offerId":"exit_yearly","title":"First year discount"},"openedAt":null,"createdAt":"2026-12-09T10:02:00.000Z"}"#
        let review = #"{"id":"m3","seq":3,"sender":"team","authorName":"Ana","body":"Rate us?","source":null,"card":{"type":"review","url":"https://apps.apple.com/app/id123?action=write-review","cardOnly":true},"openedAt":"2026-12-09T10:04:00.000Z","createdAt":"2026-12-09T10:03:00.000Z"}"#
        let future = #"{"id":"m4","seq":4,"sender":"team","authorName":null,"body":"Something new","source":null,"card":{"type":"survey"},"openedAt":null,"createdAt":"2026-12-09T10:05:00.000Z"}"#
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/chats/fodmi/config"): (200, #"{"id":"fodmi","name":"Fodmi","accentColor":"black","greeting":"Hi"}"#)
            case ("GET", "/api/v1/chats/fodmi/me"): (200, #"{"visitor":{},"conversation":{"id":"c1","status":"open"},"messages":[\#(message(1, "visitor", "Any discount?")),\#(offer),\#(review),\#(future)]}"#)
            case ("POST", "/api/v1/chats/fodmi/messages/m2/opened"): (200, offer)
            default: (404, "{}")
            }
        }
        store.tokens["fodmi"] = "rf_cv_kept"
        let chat = session()
        await chat.reload()
        XCTAssertEqual(chat.messages.map(\.card), [nil, .offer(id: "exit_yearly", title: "First year discount"),
                                                   .review(url: URL(string: "https://apps.apple.com/app/id123?action=write-review")!), nil])
        XCTAssertEqual(chat.messages[3].body, "Something new", "An unknown card still shows its text")
        XCTAssertNotNil(chat.messages[2].openedAt)
        XCTAssertEqual(chat.messages.map(\.isCardOnly), [false, false, true, false])

        await chat.opened(chat.messages[1])
        await chat.opened(chat.messages[1])
        await chat.opened(chat.messages[0])
        XCTAssertNotNil(chat.messages[1].openedAt)
        let receipts = StubServer.requests.filter { $0.url!.path.hasSuffix("/opened") }
        XCTAssertEqual(receipts.map(\.url!.path), ["/api/v1/chats/fodmi/messages/m2/opened"])
        XCTAssertEqual(receipts.first?.value(forHTTPHeaderField: "Authorization"), "Bearer rf_cv_kept")
    }
}
