import SwiftUI
import UIKit

/// How many of your team's messages the person hasn't seen yet: `SupportChat.unread`.
///
/// `SupportChatBadge` shows it and keeps it up to date; `SupportChatButton` already has one. It is checked when a
/// badge appears and whenever the app comes to the front, and goes to 0 when the chat opens. Checking doesn't mark
/// anything as delivered or read.
@MainActor
public final class SupportChatUnread: ObservableObject {
    @Published public private(set) var count = 0

    private let chat: () -> SupportChat?
    private let session: URLSession
    private let store: SupportChatTokenStore
    private var check: Task<Void, Never>?
    /// Moves on when the chat opens, so an answer asked for before that can't bring the count back.
    private var generation = 0

    init(chat: @escaping () -> SupportChat?, session: URLSession = .shared, store: SupportChatTokenStore = KeychainTokenStore()) {
        self.chat = chat
        self.session = session
        self.store = store
        NotificationCenter.default.addObserver(self, selector: #selector(cameToFront), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    @objc private func cameToFront() { Task { await refresh() } }

    /// Looks again now: after someone signs in or out, or when a reply's push arrives while the app is open.
    /// Without a connection the count stays as it was.
    public func refresh() async {
        if let check { return await check.value }
        let task = Task { await look() }
        check = task
        await task.value
        check = nil
    }

    private func look() async {
        // On screen, the chat itself is up to date and its messages count as seen.
        guard SupportChat.visibleChats == 0, let chat = chat() else { return }
        let asked = generation
        guard let found = await unread(in: chat), asked == generation else { return }
        count = max(0, found)
    }

    /// nil: couldn't tell.
    private func unread(in chat: SupportChat) async -> Int? {
        if let provider = chat.unreadProvider { return try? await provider() }
        let inbox = chat.url.lastPathComponent
        // Only a conversation this device already has: asking must not start one.
        guard let token = store.token(for: inbox) ?? store.token(for: Self.webKey(inbox)) else { return 0 }
        guard let base = SupportChatSession.apiBase(chat), let url = URL(string: base.absoluteString + "/me/unread") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        switch status {
        case 200: return (try? JSONDecoder().decode(Answer.self, from: data))?.unread
        case 401, 404: return 0 // The conversation is gone, or an older server without a count.
        default: return nil
        }
    }

    private struct Answer: Decodable { let unread: Int }

    /// The chat is on screen with its messages.
    func clear() {
        generation += 1
        if count != 0 { count = 0 }
    }

    /// The web chat keeps an anonymous person's token in its own storage and tells the app, only for this count.
    func keepWebToken(_ token: String?, for inbox: String) {
        let key = Self.webKey(inbox), valid = token.flatMap { $0.hasPrefix("rf_cv_") ? $0 : nil }
        if store.token(for: key) != valid { store.setToken(valid, for: key) }
    }

    /// Chat IDs never contain "#".
    static func webKey(_ inbox: String) -> String { "\(inbox)#web" }
}

public extension SupportChat {
    /// Team messages the person hasn't seen, in `SupportChat.shared`.
    @MainActor static let unread = SupportChatUnread(chat: { SupportChat.shared })
}

/// The red count of unseen team messages, for the corner of your own support button; nothing when there are none.
///
/// ```swift
/// Button { showsChat = true } label: { SupportChatIcon() }
///     .overlay(alignment: .topTrailing) { SupportChatBadge() }
///     .accessibilityValue(…) // say it too: `SupportChat.unread.count`
/// ```
@MainActor
public struct SupportChatBadge: View {
    @ObservedObject private var unread = SupportChat.unread
    @ScaledMetric(relativeTo: .caption2) private var size: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public var body: some View {
        ZStack {
            if unread.count > 0 {
                Text(verbatim: Self.text(unread.count))
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, size / 4)
                    .frame(minWidth: size, minHeight: size)
                    .background(Capsule().fill(Color(uiColor: .systemRed)))
                    .fixedSize()
                    .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: unread.count)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task { await unread.refresh() }
    }

    static func text(_ count: Int) -> String { count > 9 ? "9+" : "\(count)" }
}
