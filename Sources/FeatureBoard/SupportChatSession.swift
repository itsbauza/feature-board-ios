import SwiftUI
import Foundation
import Security
import UIKit
import UserNotifications

/// The support chat without a screen, for apps that draw the chat themselves in SwiftUI.
///
/// It talks to the same conversation as `SupportChatView`: start it with `run()` from your view's `.task`,
/// show `messages`, and call `send(_:)` from your composer. A signed-in person writes as themselves when
/// `SupportChat.tokenProvider` is set; otherwise the chat is anonymous and this device keeps its place in the
/// Keychain, so the same conversation comes back next time.
///
/// ```swift
/// struct MyChat: View {
///     @StateObject private var chat = SupportChatSession(source: "profile")
///     var body: some View {
///         List(chat.messages) { Text($0.body) }
///             .task { await chat.run() }
///     }
/// }
/// ```
@MainActor
public final class SupportChatSession: ObservableObject {
    public enum Phase: Equatable, Sendable {
        /// Opening: reading the chat and its conversation.
        case loading
        case ready
        /// The chat couldn't open (no connection, or a chat that isn't available). `reload()` tries again.
        case failed
    }

    /// Why a message wasn't sent. Show your own words for it.
    public enum Problem: Equatable, Sendable {
        /// Too many messages too fast: wait a moment.
        case tooFast
        /// No connection, or the server didn't answer.
        case connection
        /// The server refused the message (too long, say).
        case rejected
    }

    public struct Message: Identifiable, Hashable, Sendable {
        public enum Sender: String, Hashable, Sendable {
            /// The person using your app.
            case visitor
            /// Someone on your team.
            case team
            /// An assistant answering for the team.
            case bot
        }

        public enum Delivery: Hashable, Sendable { case sent, sending, failed }

        /// A button the team sent under their message.
        public enum Card: Hashable, Sendable {
            /// An offer your app opens itself: `id` is one of the offer IDs set up in the dashboard, `title` its name there.
            case offer(id: String, title: String)
            /// The App Store's write-a-review page for your app.
            case review(url: URL)
        }

        public let id: String
        public let sender: Sender
        /// The team member's name, when the dashboard has one.
        public let authorName: String?
        public let body: String
        public let createdAt: Date
        public internal(set) var delivery: Delivery
        /// The team's offer or review request, if this message carries one. A card type this version doesn't know is
        /// nil, and the message shows as text.
        public let card: Card?
        /// When the person first tapped the card's button (`opened(_:)`).
        public internal(set) var openedAt: Date?
        /// The team sent the card without text: `body` is only a plain line for apps without cards and for
        /// notifications, so a screen that draws the card can leave the bubble out.
        public var isCardOnly = false
        /// Someone on the team has read this message. Only for the person's own messages; one that is `sent` is
        /// already in the team's inbox, so show it as delivered until this turns true.
        public internal(set) var isRead = false
        let seq: Int

        public var isMine: Bool { sender == .visitor }
    }

    @Published public private(set) var phase: Phase = .loading
    /// The chat's name from the dashboard.
    @Published public private(set) var name = ""
    /// The chat's greeting from the dashboard. With two lines or more, the chat page shows the first as a heading.
    @Published public private(set) var greeting = ""
    /// The team's photos from the dashboard's Settings, in order, for the top of your chat; empty without any.
    @Published public private(set) var photoURLs: [URL] = []
    /// The chat's color from the dashboard, for screens the app gives no colors.
    @Published private(set) var accentColor: Color?
    /// Oldest first. Your own messages appear at once, `sending` until the server has them.
    @Published public private(set) var messages: [Message] = []
    /// The team closed the conversation; writing again reopens it.
    @Published public private(set) var isClosed = false
    /// Why the last message wasn't sent; nil once one goes through.
    @Published public private(set) var problem: Problem?
    /// Offer "Turn on notifications" now: the app sends replies as notifications (`onNotificationsAllowed`),
    /// iOS hasn't asked yet, the person has written and hasn't said "Not now".
    @Published public private(set) var offersNotifications = false
    /// Notifications were turned on from this chat: say that replies will come as notifications.
    @Published public private(set) var notificationsTurnedOn = false
    /// Offer "Get our reply by email too?" now: an anonymous person has written, the app doesn't send replies as
    /// notifications, the team has no email for them yet and they haven't said "No thanks". `saveEmail(_:)` or
    /// `declineEmail()`.
    @Published public private(set) var asksForEmail = false
    /// The email saved from this chat, to say replies will also go there.
    @Published public private(set) var savedEmail: String?

    /// Where people wrote from (`paywall`, `profile`), shown in the dashboard and webhooks.
    public let source: String?

    private let chat: SupportChat?
    private let session: URLSession
    private let store: SupportChatTokenStore
    private let pollInterval: Duration
    private var token: String?
    private var identified = false
    private var lastSeq = 0
    /// How far the team has read, and how far this person has (as last told to the server).
    private var teamReadSeq = 0
    private var reportedReadSeq = 0
    private let readNotificationStatus: () async -> UNAuthorizationStatus
    private var notificationStatus: UNAuthorizationStatus?
    /// The last status told to the server, and with which token: each is sent once, so two devices open at the same
    /// time don't keep correcting each other.
    private var reportedStatus: String?
    private var nextLocalID = 0

    /// - Parameters:
    ///   - chat: nil uses `SupportChat.shared`.
    ///   - source: Where people wrote from, shown in the dashboard and webhooks.
    public convenience init(chat: SupportChat? = nil, source: String? = nil) {
        self.init(chat: chat, source: source, session: .shared, store: KeychainTokenStore(), pollInterval: .seconds(4))
    }

    init(chat: SupportChat?, source: String?, session: URLSession, store: SupportChatTokenStore, pollInterval: Duration,
         notificationStatus: @escaping () async -> UNAuthorizationStatus = SupportChat.notificationStatus) {
        self.chat = chat
        self.source = SupportChat.validSource(source)
        self.session = session
        self.store = store
        self.pollInterval = pollInterval
        self.readNotificationStatus = notificationStatus
    }

    private var resolved: SupportChat? { chat ?? SupportChat.shared }
    private var inboxID: String { resolved?.url.lastPathComponent ?? "" }
    private var notifyDismissedKey: String { "featureboard-chat:\(inboxID):notify" }
    private var emailDismissedKey: String { "featureboard-chat:\(inboxID):email" }
    /// What the server knows about the person: an email, or an account the app vouched for.
    private var knownEmail = false

    // MARK: Running

    /// Opens the chat, then looks for replies every few seconds while the app is in front, until the task that
    /// called it is cancelled (the view went away). Call it from the chat's own `.task`: while it runs, the messages
    /// count as on screen, and the team sees them as read.
    public func run() async {
        SupportChat.visibleChats += 1
        defer { SupportChat.visibleChats -= 1 }
        // The start screen may have opened it already: then only look for what came in since.
        if phase == .ready { await poll() } else { await open() }
        seen()
        await reportRead()
        while !Task.isCancelled {
            try? await Task.sleep(for: pollInterval)
            if Task.isCancelled { break }
            guard phase == .ready, token != nil, UIApplication.shared.applicationState == .active else { continue }
            await poll()
            seen()
            await reportRead()
        }
    }

    /// What is on screen isn't new any more, for the count on the support button.
    private func seen() {
        if phase == .ready, resolved?.url == SupportChat.shared?.url { SupportChat.unread.clear() }
    }

    /// Tries again after `failed`.
    public func reload() async { await open() }

    private func open() async {
        guard resolved != nil else { phase = .failed; return }
        phase = .loading
        notificationStatus = await readNotificationStatus()
        do {
            let config: Config = try await call("/config", token: nil)
            name = config.name
            greeting = config.greeting
            photoURLs = (config.photoUrls ?? []).compactMap { URL(string: $0, relativeTo: resolved?.url)?.absoluteURL }
            accentColor = config.accentColor.flatMap(Color.init(hex:))
            await signIn()
            if let token { try await load(token: token) }
            phase = .ready
            await reportNotifications()
        } catch {
            phase = .failed
        }
    }

    /// The app's token for a signed-in person wins; without one (or when the app's server can't answer),
    /// this device's anonymous visitor, if it has written before.
    private func signIn() async {
        if let provider = resolved?.tokenProvider, let vouched = try? await provider(), vouched.hasPrefix("rf_cv_") {
            token = vouched
            identified = true
        } else {
            // A conversation started in the web chat carries on here.
            if store.token(for: inboxID) == nil, let web = store.token(for: SupportChatUnread.webKey(inboxID)) { store.setToken(web, for: inboxID) }
            token = store.token(for: inboxID)
            identified = false
        }
    }

    private func load(token: String) async throws {
        do {
            let thread: Thread = try await call("/me", token: token)
            lastSeq = thread.messages.map(\.seq).max() ?? 0
            messages = thread.messages.map(\.message)
            isClosed = thread.conversation?.status == "closed"
            knownEmail = thread.visitor.map { $0.email != nil || $0.verified == true } ?? false
            markRead(thread.conversation)
            updateOffer()
        } catch ChatError.status(401) {
            forget()
        }
    }

    func poll() async {
        guard let token else { return }
        do {
            let thread: Thread = try await call("/me?after=\(lastSeq)", token: token)
            isClosed = thread.conversation?.status == "closed"
            // Only what a look returned moves this on. A message just sent doesn't: an answer may have come in before it.
            lastSeq = max(lastSeq, thread.messages.map(\.seq).max() ?? 0)
            merge(thread.messages)
            markRead(thread.conversation)
        } catch ChatError.status(401) {
            forget()
        } catch {
            // A missed look; the next one catches up.
        }
    }

    /// The token no longer opens the conversation: an anonymous one starts over when the person writes;
    /// a signed-in person gets a fresh one from the app's server.
    private func forget() {
        if !identified { store.setToken(nil, for: inboxID) }
        token = nil
        lastSeq = 0
        knownEmail = false
        teamReadSeq = 0
        reportedReadSeq = 0
        messages = []
    }

    // MARK: Writing

    /// Sends a message, shown at once as `sending`. Returns false when it wasn't sent (`problem` says why); the
    /// message stays in the list as `failed`, for `retry(_:)`.
    @discardableResult
    public func send(_ text: String) async -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        nextLocalID += 1
        let local = Message(id: "local-\(nextLocalID)", sender: .visitor, authorName: nil, body: body, createdAt: Date(),
                            delivery: .sending, card: nil, openedAt: nil, seq: .max)
        messages.append(local)
        return await deliver(local)
    }

    /// Sends a `failed` message again.
    @discardableResult
    public func retry(_ message: Message) async -> Bool {
        guard message.delivery == .failed, let index = messages.firstIndex(where: { $0.id == message.id }) else { return false }
        messages[index].delivery = .sending
        return await deliver(messages[index])
    }

    private func deliver(_ local: Message) async -> Bool {
        problem = nil
        do {
            if token == nil, identified || resolved?.tokenProvider != nil { await signIn() }
            if token == nil {
                let created: Created = try await call("/visitors", token: nil, method: "POST", body: [String: String]())
                token = created.token
                identified = false
                store.setToken(created.token, for: inboxID)
            }
            guard let token else { throw ChatError.connection }
            var body = ["body": local.body]
            if let source { body["source"] = source }
            let sent: Sent = try await call("/messages", token: token, method: "POST", body: body)
            messages.removeAll { $0.id == local.id }
            isClosed = false
            merge([sent.message])
            updateOffer()
            Task { await reportNotifications() }
            return true
        } catch {
            if let index = messages.firstIndex(where: { $0.id == local.id }) { messages[index].delivery = .failed }
            switch error {
            case ChatError.status(429): problem = .tooFast
            case ChatError.status(let code) where (400..<500).contains(code): problem = .rejected
            default: problem = .connection
            }
            if case ChatError.status(401) = error { forget() }
            return false
        }
    }

    /// New messages from the server go in order; the ones still being sent stay last.
    private func merge(_ incoming: [MessageJSON]) {
        guard !incoming.isEmpty else { return }
        let ids = Set(incoming.map(\.id))
        var next = messages.filter { !ids.contains($0.id) }
        next.append(contentsOf: incoming.map(\.message))
        messages = next.sorted { $0.seq < $1.seq }
    }

    // MARK: Read receipts

    private func markRead(_ conversation: Conversation?) {
        teamReadSeq = max(teamReadSeq, conversation?.receipts?.team.readSeq ?? 0)
        for index in messages.indices where messages[index].isMine && messages[index].delivery == .sent && !messages[index].isRead && messages[index].seq <= teamReadSeq {
            messages[index].isRead = true
        }
    }

    /// Tells the team how far this person has read. Like the notification status, the chat works without it; a report
    /// that didn't get through goes again after the next look.
    private func reportRead() async {
        guard phase == .ready, let token, UIApplication.shared.applicationState == .active,
              let newest = messages.last(where: { !$0.isMine })?.seq, newest > reportedReadSeq else { return }
        do {
            let _: Ignored = try await call("/me/read", token: token, method: "POST", body: ["seq": newest])
            reportedReadSeq = newest
        } catch ChatError.status(404) {
            reportedReadSeq = newest // An older server without receipts.
        } catch {}
    }

    // MARK: Cards

    /// Tell the team the person tapped a card's button: the dashboard shows it as opened, and the webhook gets
    /// `message.opened`. Call it when you open the offer or the review page; only the first tap is recorded.
    public func opened(_ message: Message) async {
        guard message.card != nil, message.openedAt == nil, let token,
              let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        messages[index].openedAt = Date()
        let escaped = message.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? message.id
        let _: MessageJSON? = try? await call("/messages/\(escaped)/opened", token: token, method: "POST", body: [String: String]())
    }

    // MARK: Notifications

    /// Asks iOS for notifications; on a yes, calls the app's `onNotificationsAllowed`.
    public func turnOnNotifications() async {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        notificationStatus = granted ? .authorized : .denied
        if granted {
            notificationsTurnedOn = true
            await resolved?.onNotificationsAllowed?()
        } else {
            UserDefaults.standard.set(true, forKey: notifyDismissedKey)
        }
        updateOffer()
        await reportNotifications()
    }

    /// Tells the team whether this person gets the app's notifications. Extra information: the chat works the same
    /// when it can't be sent, or when the server is older and doesn't know it.
    private func reportNotifications() async {
        guard let token, let status = notificationStatus?.reported else { return }
        let report = "\(token):\(status)"
        guard reportedStatus != report else { return }
        reportedStatus = report
        let _: Ignored? = try? await call("/me", token: token, method: "PATCH", body: ["notifications": status])
    }

    /// "Not now": the offer doesn't come back in this chat on this device.
    public func declineNotifications() {
        UserDefaults.standard.set(true, forKey: notifyDismissedKey)
        updateOffer()
    }

    private func updateOffer() {
        let wrote = messages.contains { $0.isMine && $0.delivery == .sent }
        offersNotifications = resolved?.onNotificationsAllowed != nil && notificationStatus == .notDetermined && wrote
            && !notificationsTurnedOn && !UserDefaults.standard.bool(forKey: notifyDismissedKey)
        asksForEmail = resolved?.onNotificationsAllowed == nil && wrote && !identified && !knownEmail && savedEmail == nil
            && !UserDefaults.standard.bool(forKey: emailDismissedKey)
    }

    // MARK: Email

    /// Saves the person's email, so the team's reply also goes there. Returns false when it wasn't saved: `problem`
    /// says why (`.rejected` for an address the server doesn't take).
    @discardableResult
    public func saveEmail(_ email: String) async -> Bool {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, let token else { return false }
        problem = nil
        do {
            let saved: Visitor = try await call("/me", token: token, method: "PATCH", body: ["email": email])
            savedEmail = saved.email ?? email
            knownEmail = true
            updateOffer()
            return true
        } catch {
            switch error {
            case ChatError.status(429): problem = .tooFast
            case ChatError.status(let code) where (400..<500).contains(code): problem = .rejected
            default: problem = .connection
            }
            return false
        }
    }

    /// "No thanks": the question doesn't come back in this chat on this device.
    public func declineEmail() {
        UserDefaults.standard.set(true, forKey: emailDismissedKey)
        updateOffer()
    }

    // MARK: The chat API

    private enum ChatError: Error { case status(Int), connection }

    private func call<T: Decodable>(_ path: String, token: String?, method: String = "GET", body: (any Encodable)? = nil) async throws -> T {
        guard let base = resolved.flatMap(Self.apiBase),
              let url = URL(string: base.absoluteString + path) else { throw ChatError.connection }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw ChatError.connection }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw ChatError.connection }
        guard (200..<300).contains(status) else { throw ChatError.status(status) }
        do { return try Self.decoder.decode(T.self, from: data) } catch { throw ChatError.connection }
    }

    /// `https://host/chat/<id>` → `https://host/api/v1/chats/<id>`.
    static func apiBase(_ chat: SupportChat) -> URL? {
        guard var components = URLComponents(url: chat.url, resolvingAgainstBaseURL: false) else { return nil }
        let id = chat.url.lastPathComponent
        guard !id.isEmpty, id != "/",
              let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) else { return nil }
        components.percentEncodedPath = "/api/v1/chats/\(escaped)"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) { return date }
            if let date = try? Date(text, strategy: .iso8601) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a date: \(text)"))
        }
        return decoder
    }()

    private struct Config: Decodable { let name: String; let greeting: String; let photoUrls: [String]?; let accentColor: String? }
    private struct Conversation: Decodable {
        struct Receipts: Decodable { struct Team: Decodable { let readSeq: Int }; let team: Team }
        let id: String
        let status: String
        /// nil from a server without receipts.
        let receipts: Receipts?
    }
    private struct Visitor: Decodable { let email: String?; let verified: Bool? }
    private struct Thread: Decodable { let visitor: Visitor?; let conversation: Conversation?; let messages: [MessageJSON] }
    private struct Created: Decodable { let token: String }
    private struct Ignored: Decodable {}
    private struct Sent: Decodable { let message: MessageJSON }
    private struct MessageJSON: Decodable {
        let id: String
        let seq: Int
        let sender: String
        let authorName: String?
        let body: String
        let createdAt: Date
        let card: CardJSON?
        let openedAt: Date?

        var message: Message {
            var message = Message(id: id, sender: Message.Sender(rawValue: sender) ?? .team, authorName: authorName, body: body,
                                  createdAt: createdAt, delivery: .sent, card: card?.card, openedAt: openedAt, seq: seq)
            message.isCardOnly = card?.card != nil && card?.cardOnly == true
            return message
        }
    }
    /// Decoded loosely, so a card the server adds later doesn't stop the conversation from loading.
    private struct CardJSON: Decodable {
        let type: String
        let offerId: String?
        let title: String?
        let url: String?
        let cardOnly: Bool?

        var card: Message.Card? {
            switch type {
            case "offer": offerId.map { .offer(id: $0, title: title ?? "") }
            case "review": url.flatMap(URL.init(string:)).map { .review(url: $0) }
            default: nil
            }
        }
    }
}

/// Where an anonymous visitor's token is kept between launches.
protocol SupportChatTokenStore {
    func token(for inbox: String) -> String?
    func setToken(_ token: String?, for inbox: String)
}

/// The Keychain, this device only: the token reads the conversation, so it isn't left in plain defaults.
struct KeychainTokenStore: SupportChatTokenStore {
    private func query(_ inbox: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "FeatureBoard.SupportChat",
         kSecAttrAccount as String: inbox]
    }

    func token(for inbox: String) -> String? {
        var query = query(inbox)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setToken(_ token: String?, for inbox: String) {
        SecItemDelete(query(inbox) as CFDictionary)
        guard let token, let data = token.data(using: .utf8) else { return }
        var item = query(inbox)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

extension Color {
    /// `#rrggbb`, as the dashboard stores colors.
    init?(hex: String) {
        guard hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 0xff) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
}
