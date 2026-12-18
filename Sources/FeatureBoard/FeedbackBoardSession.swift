import Foundation

/// A feature request board without a screen: what the native Feedback screens show, and every write they make.
/// Reading is public; votes, posts, comments, reports and blocks need a board session from the app's `tokenProvider`.
/// App Store guideline 1.2: people agree to the community guidelines before anything they write is shared,
/// and can report a post, block its author and unblock everyone again.
@MainActor
final class FeedbackBoardSession: ObservableObject {
    enum Sort: String, CaseIterable { case top, new }
    enum Phase: Equatable { case loading, ready, failed(String) }
    enum TargetType: String { case request, comment }
    enum Reason: String, CaseIterable { case offensive, harassment, spam, other }

    struct Config: Decodable, Equatable {
        let id: String
        let name: String
        let accentColor: String?
        let writeAccess: String?
        let requireApproval: Bool?
    }

    struct Request: Decodable, Identifiable, Equatable {
        enum Status: String, Decodable { case open, planned, in_progress, completed, closed }
        let id: String
        var title: String
        var details: String
        var authorName: String?
        var voteCount: Int
        var commentCount: Int
        var createdAt: String
        var voted: Bool
        var status: Status?
        var pending: Bool?
        var mine: Bool?

        var isPending: Bool { pending == true }
        var isMine: Bool { mine == true }
        var isDone: Bool { status == .completed || status == .closed }
    }

    struct Comment: Decodable, Identifiable, Equatable {
        let id: String
        var body: String
        var authorName: String?
        var createdAt: String
        var isTeam: Bool?
        var pending: Bool?
        var mine: Bool?
    }

    struct Page<T: Decodable>: Decodable { let items: [T]; let nextCursor: String? }
    private struct Me: Decodable { let termsAccepted: Bool; let blockedCount: Int }
    private struct Blocked: Decodable { let blockedCount: Int }
    private struct Problem: Decodable { let message: String? }

    enum BoardError: Error, Equatable {
        case http(Int, String?)
        case connection
        /// The app couldn't give a board session (no subscription, signed out): reading still works.
        case noAccess

        var message: String {
            switch self {
            case .http(429, _): String(localized: "A little too fast. Please wait a moment and try again.", bundle: .module)
            case .http(404, _): String(localized: "This request is no longer available.", bundle: .module)
            case .http(let status, _) where status >= 500: String(localized: "We couldn't connect to the board. Please try again.", bundle: .module)
            case .http(_, let message?): message
            case .http, .connection: String(localized: "Check your connection and try again.", bundle: .module)
            case .noAccess: String(localized: "Posting and voting aren't available right now.", bundle: .module)
            }
        }
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var config: Config?
    @Published var sort: Sort = .top
    /// The requests in the list, in order; `requests` holds the latest copy of each, which the request screen reads too.
    @Published private(set) var listIDs: [String] = []
    @Published private(set) var requests: [String: Request] = [:]
    @Published private(set) var cursor: String?
    @Published private(set) var loadingMore = false
    /// True until the first list arrives, and while a new sort or search loads.
    @Published private(set) var loadingList = true
    @Published private(set) var listError: String?
    @Published private(set) var voting: Set<String> = []
    /// Why this person can read but not post or vote, with a way to try again. Nil when they can.
    @Published private(set) var accessNotice: String?
    @Published private(set) var blockedCount = 0
    /// True while a write waits for the person to agree to the community guidelines.
    @Published var asksForTerms = false

    private let feedback: SupportFeedback?
    private let session: URLSession
    private var token: String?
    private var tokenDate: Date?
    private var termsWaiter: CheckedContinuation<Bool, Never>?
    private var listGeneration = 0
    private(set) var query = ""

    init(feedback: SupportFeedback?, session: URLSession = .shared) {
        self.feedback = feedback
        self.session = session
    }

    var listed: [Request] { listIDs.compactMap { requests[$0] } }
    var reviewsPosts: Bool { config?.requireApproval == true }

    // MARK: Reading

    /// Opens the board: its settings, a board session if the app can give one (for votes and "mine"), then the list.
    func load() async {
        if config == nil { phase = .loading }
        do {
            config = try await call("/config")
            phase = .ready
        } catch {
            phase = .failed((error as? BoardError ?? .connection).message)
            return
        }
        await signInQuietly()
        await reloadList()
    }

    /// Asks the app for a session again, after "Try again" on the notice.
    func retryAccess() async {
        token = nil
        await signInQuietly()
        await reloadList()
    }

    func search(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != query else { return }
        query = trimmed
        await reloadList()
    }

    func reloadList() async {
        listGeneration += 1
        let generation = listGeneration
        listError = nil
        loadingList = true
        defer { if generation == listGeneration { loadingList = false } }
        do {
            let page: Page<Request> = try await call("/requests?\(listQuery(cursor: nil))", token: token)
            guard generation == listGeneration else { return }
            remember(page.items)
            listIDs = page.items.map(\.id)
            cursor = page.nextCursor
        } catch {
            guard generation == listGeneration else { return }
            listError = (error as? BoardError ?? .connection).message
        }
    }

    func loadMore() async {
        guard let cursor, !loadingMore else { return }
        let generation = listGeneration
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page: Page<Request> = try await call("/requests?\(listQuery(cursor: cursor))", token: token)
            guard generation == listGeneration else { return }
            remember(page.items)
            let known = Set(listIDs)
            listIDs += page.items.map(\.id).filter { !known.contains($0) }
            self.cursor = page.nextCursor
        } catch {
            guard generation == listGeneration else { return }
            listError = (error as? BoardError ?? .connection).message
        }
    }

    /// The requests that look like a title someone is typing, so they can vote instead of posting it again.
    func similar(to title: String) async -> [Request] {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 3 else { return [] }
        let page: Page<Request>? = try? await call("/requests?\(Self.form(["q": text, "sort": "top", "limit": "3"]))", token: token)
        page.map { remember($0.items) }
        return page?.items ?? []
    }

    func request(_ id: String) async throws -> Request {
        let request: Request = try await call("/requests/\(Self.escape(id))", token: token)
        remember([request])
        return request
    }

    func comments(for id: String, cursor: String? = nil) async throws -> Page<Comment> {
        var query = ["limit": "20"]
        if let cursor { query["cursor"] = cursor }
        return try await call("/requests/\(Self.escape(id))/comments?\(Self.form(query))", token: token)
    }

    // MARK: Writing

    func vote(_ request: Request) async throws {
        guard !voting.contains(request.id) else { return }
        voting.insert(request.id)
        defer { voting.remove(request.id) }
        let updated: Request? = try await write { token in
            try await self.call("/requests/\(Self.escape(request.id))/vote", token: token, method: "PUT", body: ["voted": !request.voted])
        }
        if let updated { remember([updated]) }
    }

    func create(title: String, details: String) async throws -> Request? {
        let body = ["title": title.trimmingCharacters(in: .whitespacesAndNewlines), "details": details.trimmingCharacters(in: .whitespacesAndNewlines)]
        let created: Request? = try await write { token in try await self.call("/requests", token: token, method: "POST", body: body) }
        if let created {
            remember([created])
            listIDs.insert(created.id, at: 0)
        }
        return created
    }

    func comment(on request: Request, body: String) async throws -> Comment? {
        let text = ["body": body.trimmingCharacters(in: .whitespacesAndNewlines)]
        let comment: Comment? = try await write { token in
            try await self.call("/requests/\(Self.escape(request.id))/comments", token: token, method: "POST", body: text)
        }
        if let comment, comment.pending != true, var latest = requests[request.id] {
            latest.commentCount += 1
            remember([latest])
        }
        return comment
    }

    /// Reports a post. The team reviews it within 24 hours, and the person doesn't see it again.
    @discardableResult
    func report(_ type: TargetType, id: String, reason: Reason) async throws -> Bool {
        let body = ["targetType": type.rawValue, "targetId": id, "reason": reason.rawValue]
        let sent: Ignored? = try await write { token in try await self.call("/reports", token: token, method: "POST", body: body) }
        if sent != nil, type == .request { forget(id) }
        return sent != nil
    }

    /// Hides everything the post's author wrote. They aren't told.
    @discardableResult
    func block(_ type: TargetType, id: String) async throws -> Bool {
        let body = ["targetType": type.rawValue, "targetId": id]
        let blocked: Blocked? = try await write { token in try await self.call("/blocks", token: token, method: "POST", body: body) }
        guard let blocked else { return false }
        blockedCount = blocked.blockedCount
        if type == .request { forget(id) }
        await reloadList()
        return true
    }

    func unblockEveryone() async throws {
        let done: Blocked? = try await write { token in try await self.call("/blocks", token: token, method: "DELETE") }
        if let done {
            blockedCount = done.blockedCount
            await reloadList()
        }
    }

    @discardableResult
    func delete(_ type: TargetType, id: String, from request: Request? = nil, published: Bool = true) async throws -> Bool {
        let path = type == .request ? "/requests/\(Self.escape(id))" : "/comments/\(Self.escape(id))"
        let done: Ignored? = try await write { token in try await self.call(path, token: token, method: "DELETE") }
        guard done != nil else { return false }
        if type == .request { forget(id) }
        if type == .comment, published, let request, var latest = requests[request.id] {
            latest.commentCount = max(0, latest.commentCount - 1)
            remember([latest])
        }
        return true
    }

    // MARK: Community guidelines

    /// "I agree": saves it, then the post that asked for it is sent.
    func acceptTerms() async throws {
        let _: Ignored? = try await write(askingForTerms: false) { token in
            try await self.call("/terms", token: token, method: "POST", body: ["accepted": true])
        }
        asksForTerms = false
        termsWaiter?.resume(returning: true)
        termsWaiter = nil
    }

    /// Cancel, or the guidelines sheet swiped away: the post isn't sent.
    func declineTerms() {
        asksForTerms = false
        termsWaiter?.resume(returning: false)
        termsWaiter = nil
    }

    // MARK: Sessions

    /// Board sessions last five minutes; one is reused for four.
    private func currentToken(fresh: Bool = false) async throws -> String {
        if !fresh, let token, let tokenDate, Date().timeIntervalSince(tokenDate) < 240 { return token }
        guard let feedback else { throw BoardError.noAccess }
        do {
            let token = try await feedback.tokenProvider()
            self.token = token
            tokenDate = Date()
            accessNotice = nil
            return token
        } catch {
            token = nil
            accessNotice = Self.accessMessage(for: error, paid: config?.writeAccess == "paid")
            throw BoardError.noAccess
        }
    }

    private func signInQuietly() async {
        guard feedback != nil else { return }
        guard let token = try? await currentToken() else { return }
        if let me: Me = try? await call("/me", token: token) { blockedCount = me.blockedCount }
    }

    /// A write with a session: a refused session is renewed once, and the guidelines are asked for when the board needs them.
    /// Nil when the person can't post (the notice says why) or chose not to agree.
    private func write<T>(askingForTerms: Bool = true, _ operation: @escaping (String) async throws -> T) async throws -> T? {
        func attempt(fresh: Bool) async throws -> T? {
            let token = try await currentToken(fresh: fresh)
            do {
                return try await operation(token)
            } catch BoardError.http(428, _) where askingForTerms {
                guard await agreeToTerms() else { return nil }
                return try await operation(token)
            }
        }
        do {
            do {
                return try await attempt(fresh: false)
            } catch BoardError.http(let status, _) where status == 401 || status == 403 {
                return try await attempt(fresh: true)
            }
        } catch BoardError.noAccess {
            return nil
        } catch BoardError.http(let status, _) where status == 401 || status == 403 {
            token = nil
            accessNotice = Self.accessMessage(for: AppStoreSessions.Failure.rejected(status: status), paid: config?.writeAccess == "paid")
            return nil
        }
    }

    private func agreeToTerms() async -> Bool {
        termsWaiter?.resume(returning: false)
        return await withCheckedContinuation { continuation in
            termsWaiter = continuation
            asksForTerms = true
        }
    }

    static func accessMessage(for error: any Error, paid: Bool) -> String {
        switch error as? AppStoreSessions.Failure {
        case .noSubscription, .rejected(status: 403):
            String(localized: "You can read requests. Posting and voting are for members with an active subscription.", bundle: .module)
        default:
            paid ? String(localized: "You can read requests. Posting and voting are for members with an active subscription.", bundle: .module)
                 : String(localized: "You can read requests, but posting and voting aren't available right now.", bundle: .module)
        }
    }

    // MARK: HTTP

    private struct Ignored: Decodable {}

    private func remember(_ items: [Request]) {
        for item in items { requests[item.id] = item }
    }

    private func forget(_ id: String) {
        listIDs.removeAll { $0 == id }
    }

    private func listQuery(cursor: String?) -> String {
        var query = ["sort": sort.rawValue, "q": self.query, "limit": "20"]
        if let cursor { query["cursor"] = cursor }
        return Self.form(query)
    }

    static func form(_ values: [String: String]) -> String {
        var components = URLComponents()
        components.queryItems = values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // A + in a search would otherwise read as a space.
        return (components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }

    static func escape(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? id
    }

    /// `https://<host>/board/<id>` (or `/b/<id>`) → `https://<host>/api/v1/boards/<id>`.
    static func apiBase(_ board: URL) -> URL? {
        let parts = board.pathComponents
        guard parts.count == 3, parts[1] == "board" || parts[1] == "b",
              var components = URLComponents(url: board, resolvingAgainstBaseURL: false) else { return nil }
        components.path = "/api/v1/boards/\(parts[2])"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private func call<T: Decodable>(_ path: String, token: String? = nil, method: String = "GET", body: (any Encodable)? = nil) async throws -> T {
        guard let board = feedback?.url, let base = Self.apiBase(board), let url = URL(string: base.absoluteString + path) else {
            throw BoardError.connection
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw BoardError.connection }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw BoardError.connection }
        guard (200..<300).contains(status) else {
            throw BoardError.http(status, (try? JSONDecoder().decode(Problem.self, from: data))?.message)
        }
        if status == 204 || data.isEmpty, let empty = Ignored() as? T { return empty }
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw BoardError.connection }
    }
}
