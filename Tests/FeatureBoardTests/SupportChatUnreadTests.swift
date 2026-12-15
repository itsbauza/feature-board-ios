import XCTest
@testable import FeatureBoard

@MainActor
final class SupportChatUnreadTests: XCTestCase {
    private var store = MemoryStore()
    private let url = URL(string: "https://chat.example/chat/fodmi")!

    override func setUp() {
        StubServer.requests = []
        store = MemoryStore()
    }

    private func unread(_ chat: SupportChat? = nil) -> SupportChatUnread {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        let chat = chat ?? SupportChat(url: url)
        return SupportChatUnread(chat: { chat }, session: URLSession(configuration: configuration), store: store)
    }

    func testSomeoneWhoNeverWroteHasNoneAndNothingIsAsked() async {
        let unread = unread()
        await unread.refresh()
        XCTAssertEqual(unread.count, 0)
        XCTAssertTrue(StubServer.requests.isEmpty)
    }

    func testThisDevicesConversationIsCounted() async {
        StubServer.handler = { _ in (200, #"{"unread":3}"#) }
        store.tokens["fodmi"] = "rf_cv_kept"
        let unread = unread()
        await unread.refresh()
        XCTAssertEqual(unread.count, 3)
        XCTAssertEqual(StubServer.requests.map { $0.url!.path }, ["/api/v1/chats/fodmi/me/unread"])
        XCTAssertEqual(StubServer.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer rf_cv_kept")
    }

    func testTheWebChatsConversationIsCountedUntilItIsGone() async {
        StubServer.handler = { _ in (200, #"{"unread":1}"#) }
        let unread = unread()
        unread.keepWebToken("rf_cv_web", for: "fodmi")
        await unread.refresh()
        XCTAssertEqual(unread.count, 1)
        XCTAssertEqual(StubServer.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer rf_cv_web")
        XCTAssertNil(store.tokens["fodmi"], "The app's own chat screen keeps its own place")
        unread.keepWebToken("something else", for: "fodmi")
        await unread.refresh()
        XCTAssertEqual(unread.count, 0)
    }

    func testASignedInPersonIsCountedByTheAppsBackendWithoutAskingForAToken() async {
        var asked = 0
        let unread = unread(SupportChat(url: url, tokenProvider: { asked += 1; return "rf_cv_me" }, unreadProvider: { 12 }))
        await unread.refresh()
        XCTAssertEqual(unread.count, 12)
        XCTAssertEqual(asked, 0)
        XCTAssertTrue(StubServer.requests.isEmpty)
        XCTAssertEqual([1, 9, 10].map(SupportChatBadge.text), ["1", "9", "9+"])
    }

    func testTheCountStaysWhenItCantBeCheckedAndGoesWithTheConversation() async {
        var answer = (200, #"{"unread":2}"#)
        StubServer.handler = { _ in answer }
        store.tokens["fodmi"] = "rf_cv_kept"
        let unread = unread()
        await unread.refresh()
        answer = (503, "{}")
        await unread.refresh()
        XCTAssertEqual(unread.count, 2)
        answer = (401, "{}")
        await unread.refresh()
        XCTAssertEqual(unread.count, 0)
    }

    func testOpeningTheChatClearsItEvenWithACheckOnItsWay() async {
        var answer: CheckedContinuation<Int, Never>?
        let unread = unread(SupportChat(url: url, unreadProvider: { await withCheckedContinuation { answer = $0 } }))
        let check = Task { await unread.refresh() }
        while answer == nil { await Task.yield() }
        unread.clear()
        answer?.resume(returning: 4)
        await check.value
        XCTAssertEqual(unread.count, 0)
    }

    func testAChatOnScreenIsntChecked() async {
        SupportChat.visibleChats += 1
        defer { SupportChat.visibleChats -= 1 }
        let unread = unread(SupportChat(url: url, unreadProvider: { 5 }))
        await unread.refresh()
        XCTAssertEqual(unread.count, 0)
    }
}
