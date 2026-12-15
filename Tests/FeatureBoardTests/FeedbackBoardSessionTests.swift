import XCTest
@testable import FeatureBoard

private func item(_ id: String, votes: Int = 3, voted: Bool = false, status: String = "open") -> String {
    #"{"id":"\#(id)","title":"Idea \#(id)","details":"Details for \#(id)","authorName":"Ana","voteCount":\#(votes),"commentCount":1,"createdAt":"2026-12-01T10:00:00.000Z","voted":\#(voted),"status":"\#(status)","pending":false,"mine":false}"#
}

@MainActor
final class FeedbackBoardSessionTests: XCTestCase {
    private var tokensGiven = 0

    override func setUp() {
        StubServer.requests = []
        tokensGiven = 0
    }

    private func board(token: Bool = true) -> FeedbackBoardSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        let feedback = SupportFeedback(url: URL(string: "https://feedback.example/board/fodmi")!) { [unowned self] in
            guard token else { throw AppStoreSessions.Failure.noSubscription }
            tokensGiven += 1
            return "rf_board_\(tokensGiven)"
        }
        return FeedbackBoardSession(feedback: feedback, session: URLSession(configuration: configuration))
    }

    private static let config = ##"{"id":"fodmi","name":"Fodmi","accentColor":"#2f9e6b","writeAccess":"paid","requireApproval":true}"##

    func testTheAPILivesBesideTheBoardLink() {
        XCTAssertEqual(FeedbackBoardSession.apiBase(URL(string: "https://feedback.example/board/fodmi?x=1")!)?.absoluteString,
                       "https://feedback.example/api/v1/boards/fodmi")
        XCTAssertEqual(FeedbackBoardSession.apiBase(URL(string: "https://feedback.example/b/fodmi")!)?.absoluteString,
                       "https://feedback.example/api/v1/boards/fodmi")
        XCTAssertNil(FeedbackBoardSession.apiBase(URL(string: "https://feedback.example/chat/fodmi")!))
    }

    func testTheBoardOpensWithASessionAndVotesWithTheSameOne() async throws {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/boards/fodmi/config"): (200, Self.config)
            case ("GET", "/api/v1/boards/fodmi/me"): (200, #"{"termsAccepted":true,"blockedCount":2}"#)
            case ("GET", "/api/v1/boards/fodmi/requests"): (200, #"{"items":[\#(item("a", votes: 9)),\#(item("b", status: "completed"))],"nextCursor":null}"#)
            case ("PUT", "/api/v1/boards/fodmi/requests/a/vote"): (200, item("a", votes: 10, voted: true))
            default: (404, "{}")
            }
        }
        let board = board()
        await board.load()
        XCTAssertEqual(board.phase, .ready)
        XCTAssertEqual(board.listed.map(\.id), ["a", "b"])
        XCTAssertEqual(board.listed.map(\.isDone), [false, true])
        XCTAssertEqual(board.blockedCount, 2)
        XCTAssertNil(board.accessNotice)

        try await board.vote(board.listed[0])
        XCTAssertEqual(board.requests["a"]?.voteCount, 10)
        XCTAssertEqual(board.requests["a"]?.voted, true)
        XCTAssertEqual(tokensGiven, 1, "A session is reused while it lasts")
        let vote = StubServer.requests.last!
        XCTAssertEqual(vote.value(forHTTPHeaderField: "Authorization"), "Bearer rf_board_1")
        XCTAssertEqual(String(decoding: vote.httpBody!, as: UTF8.self), #"{"voted":true}"#)
    }

    func testTheFirstPostWaitsForTheGuidelinesThenIsSent() async throws {
        var accepted = false
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/boards/fodmi/config"): (200, Self.config)
            case ("GET", "/api/v1/boards/fodmi/me"): (200, #"{"termsAccepted":false,"blockedCount":0}"#)
            case ("GET", "/api/v1/boards/fodmi/requests"): (200, #"{"items":[],"nextCursor":null}"#)
            case ("POST", "/api/v1/boards/fodmi/terms"): { accepted = true; return (200, #"{"termsAccepted":true}"#) }()
            case ("POST", "/api/v1/boards/fodmi/requests"):
                accepted ? (201, item("new")) : (428, #"{"message":"Agree to the community guidelines before posting."}"#)
            default: (404, "{}")
            }
        }
        let board = board()
        await board.load()
        let posting = Task { try await board.create(title: "  Offline sync ", details: "Keep my lists without signal.") }
        while !board.asksForTerms { await Task.yield() }
        try await board.acceptTerms()
        let created = try await posting.value
        XCTAssertEqual(created?.id, "new")
        XCTAssertFalse(board.asksForTerms)
        XCTAssertEqual(board.listIDs.first, "new")
        let post = StubServer.requests.last { $0.url!.path.hasSuffix("/requests") && $0.httpMethod == "POST" }!
        XCTAssertTrue(String(decoding: post.httpBody!, as: UTF8.self).contains(#""title":"Offline sync""#))
    }

    func testDecliningTheGuidelinesSendsNothing() async throws {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/boards/fodmi/config"): (200, Self.config)
            case ("GET", "/api/v1/boards/fodmi/requests"): (200, #"{"items":[\#(item("a"))],"nextCursor":null}"#)
            case ("POST", "/api/v1/boards/fodmi/requests/a/comments"): (428, "{}")
            default: (404, "{}")
            }
        }
        let board = board()
        await board.load()
        let commenting = Task { try await board.comment(on: board.listed[0], body: "Me too") }
        while !board.asksForTerms { await Task.yield() }
        board.declineTerms()
        let comment = try await commenting.value
        XCTAssertNil(comment)
        XCTAssertEqual(board.requests["a"]?.commentCount, 1)
    }

    func testWithoutASubscriptionTheBoardIsReadOnlyAndSaysWhy() async throws {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/boards/fodmi/config"): (200, Self.config)
            case ("GET", "/api/v1/boards/fodmi/requests"): (200, #"{"items":[\#(item("a"))],"nextCursor":null}"#)
            default: (404, "{}")
            }
        }
        let board = board(token: false)
        await board.load()
        XCTAssertEqual(board.listed.count, 1)
        XCTAssertEqual(board.accessNotice, "You can read requests. Posting and voting are for members with an active subscription.")
        try await board.vote(board.listed[0])
        XCTAssertFalse(StubServer.requests.contains { $0.httpMethod == "PUT" }, "No vote without a session")
    }

    func testARefusedSessionIsRenewedOnce() async throws {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/boards/fodmi/config"): (200, Self.config)
            case ("GET", "/api/v1/boards/fodmi/requests"): (200, #"{"items":[\#(item("a"))],"nextCursor":null}"#)
            case ("PUT", "/api/v1/boards/fodmi/requests/a/vote"):
                request.value(forHTTPHeaderField: "Authorization") == "Bearer rf_board_2" ? (200, item("a", votes: 4, voted: true)) : (401, "{}")
            default: (404, "{}")
            }
        }
        let board = board()
        await board.load()
        try await board.vote(board.listed[0])
        XCTAssertEqual(tokensGiven, 2)
        XCTAssertEqual(board.requests["a"]?.voted, true)
    }

    func testReportingOrBlockingARequestTakesItOffTheList() async throws {
        StubServer.handler = { request in
            switch (request.httpMethod, request.url!.path) {
            case ("GET", "/api/v1/boards/fodmi/config"): (200, Self.config)
            case ("GET", "/api/v1/boards/fodmi/requests"): (200, #"{"items":[\#(item("a")),\#(item("b"))],"nextCursor":null}"#)
            case ("POST", "/api/v1/boards/fodmi/reports"): (200, #"{"reported":true}"#)
            default: (404, "{}")
            }
        }
        let board = board()
        await board.load()
        let sent = try await board.report(.request, id: "a", reason: .spam)
        XCTAssertTrue(sent)
        XCTAssertEqual(board.listIDs, ["b"])
        XCTAssertEqual(String(decoding: StubServer.requests.last!.httpBody!, as: UTF8.self).contains(#""reason":"spam""#), true)
    }

    func testSearchesKeepAPlusSign() {
        XCTAssertEqual(FeedbackBoardSession.form(["q": "C++ export", "sort": "top"]), "q=C%2B%2B%20export&sort=top")
    }
}
